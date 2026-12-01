#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# ==========================================
# CONFIGURAZIONE DI DEFAULT
# (Puoi sovrascriverli via variabili d'ambiente)
# ==========================================
SRC_CONTEXT="${SRC_CONTEXT:-}"
DST_CONTEXT="${DST_CONTEXT:-}"
DEBUG="${DEBUG:-false}"

NAMESPACE=""
SKIP_CONFIRM=false
REPLACE_REFS=false
SRC_PATTERNS=()
SRC_PATTERNS_JSON="[]"
SRC_DOMAINS=()
DST_DOMAINS=()
REPLACE_MAP_JSON="[]"
CLUSTER_REF_WARNINGS=()
READY_NAMES=()
READY_JSON=()
READY_REPLACE=()
FAILED_NAMES=()
SKIPPED_NAMES=()
REPLACED_NAMES=()

# ==========================================
# FUNZIONI
# ==========================================
usage() {
    cat <<EOF
Uso: $0 [OPZIONI] <cm-name> [cm-name ...]

Migra una o più ConfigMap da un cluster OpenShift sorgente a uno destinazione.
Nome, namespace, dati, label e annotazioni non cluster-specifiche vengono preservati.

Se una ConfigMap esiste già sul cluster destinazione, viene chiesta conferma
per sostituirla (cancellazione e ricreazione). Con -y la sostituzione è automatica.

Opzioni:
  -s <context>    Context oc/kubectl del cluster sorgente (obbligatorio)
  -d <context>    Context oc/kubectl del cluster destinazione (obbligatorio)
  -n <namespace>  Namespace delle ConfigMap
                  (default: progetto corrente del context sorgente)
  -R              Sostituisci automaticamente i riferimenti al dominio del
                  cluster sorgente con quello del cluster destinazione.
                  Senza -R viene chiesta conferma se vengono trovati riferimenti.
  -y              Salta tutte le conferme interattive (inclusa sostituzione
                  di risorse esistenti)
  -v              Modalità debug
  -h              Mostra questo messaggio di aiuto

Variabili d'ambiente:
  SRC_CONTEXT       Alternativa a -s
  DST_CONTEXT       Alternativa a -d

Esempi:
  $0 -s cluster-a -d cluster-b my-config
  $0 -s cluster-a -d cluster-b -n my-project cm-a cm-b cm-c
  $0 -s cluster-a -d cluster-b -y my-config
  $0 -s cluster-a -d cluster-b -R -y cm-a cm-b
EOF
    exit 1
}

export_and_clean_cm() {
    local name="$1"
    local raw
    debug "Esporto ConfigMap '$name' da namespace '$NAMESPACE' (context: $SRC_CONTEXT)"
    if ! raw=$(oc --context "$SRC_CONTEXT" -n "$NAMESPACE" get cm "$name" -o json 2>/dev/null); then
        echo "Errore: ConfigMap '$name' non trovata nel namespace '$NAMESPACE' sul cluster sorgente." >&2
        return 1
    fi

    printf '%s\n' "$raw" | jq '
        del(
            .metadata.uid,
            .metadata.resourceVersion,
            .metadata.creationTimestamp,
            .metadata.selfLink,
            .metadata.managedFields,
            .metadata.generation,
            .metadata.ownerReferences,
            .metadata.finalizers,
            .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"],
            .status
        )
        | if (.metadata.annotations // {} | length) == 0 then del(.metadata.annotations) else . end
    '
}

resource_summary() {
    local json="$1"
    local data_count binary_count labels
    data_count=$(printf '%s\n' "$json" | jq -r '(.data // {}) | length')
    binary_count=$(printf '%s\n' "$json" | jq -r '(.binaryData // {}) | length')
    labels=$(printf '%s\n' "$json" | jq -r '
        if (.metadata.labels // {} | length) > 0
        then [.metadata.labels | to_entries[] | "\(.key)=\(.value)"] | join(", ")
        else "(nessuna)"
        end
    ')
    echo "  chiavi data: $data_count, binaryData: $binary_count, labels: $labels"
}

prepare_cm() {
    local name="$1"
    local clean exists_on_dst=false

    if oc --context "$DST_CONTEXT" -n "$NAMESPACE" get cm "$name" &>/dev/null; then
        exists_on_dst=true
    fi

    echo "Esporto ConfigMap '$name' dal cluster sorgente..."
    if ! clean=$(export_and_clean_cm "$name"); then
        return 1
    fi

    echo "ConfigMap '$name'"
    resource_summary "$clean"
    if [[ "$exists_on_dst" == "true" ]]; then
        echo "  ⚠ Esiste già sul cluster destinazione"
    fi

    if [[ "$DEBUG" == "true" ]]; then
        echo "[DEBUG] Definizione ConfigMap pulita:" >&2
        printf '%s\n' "$clean" | jq . >&2
    fi

    READY_NAMES+=("$name")
    READY_JSON+=("$clean")
    READY_REPLACE+=("$exists_on_dst")
}

confirm_replacements() {
    local i name ans
    for i in "${!READY_NAMES[@]}"; do
        [[ "${READY_REPLACE[$i]}" == "true" ]] || continue
        name="${READY_NAMES[$i]}"
        if [[ "$SKIP_CONFIRM" == "true" || ! -t 0 ]]; then
            echo "⚠ La ConfigMap '$name' esiste già: verrà sostituita."
            continue
        fi
        read -rp "La ConfigMap '$name' esiste già sul destinazione. Sostituire? [s/N] " ans || true
        if [[ "$ans" =~ ^[sySY]$ ]]; then
            echo "⚠ Attenzione: la sostituzione eliminerà e ricreerà la ConfigMap '$name'."
        else
            echo "  Saltata."
            SKIPPED_NAMES+=("$name")
            unset "READY_NAMES[$i]" "READY_JSON[$i]" "READY_REPLACE[$i]"
        fi
    done
    # Compatta gli array dopo eventuali unset
    local names=() jsons=() replaces=()
    for i in "${!READY_NAMES[@]}"; do
        names+=("${READY_NAMES[$i]}")
        jsons+=("${READY_JSON[$i]}")
        replaces+=("${READY_REPLACE[$i]}")
    done
    if [[ ${#names[@]} -gt 0 ]]; then
        READY_NAMES=("${names[@]}")
        READY_JSON=("${jsons[@]}")
        READY_REPLACE=("${replaces[@]}")
    else
        READY_NAMES=()
        READY_JSON=()
        READY_REPLACE=()
    fi
}

apply_cm() {
    local name="$1" json="$2" do_replace="$3"

    if [[ "$do_replace" == "true" ]]; then
        echo "Sostituisco ConfigMap '$name' sul cluster destinazione (eliminazione e ricreazione)..."
        replace_resource cm "$name" "$json" || return 1
        echo "✔ ConfigMap '$name' sostituita sul cluster destinazione"
        REPLACED_NAMES+=("$name")
        return 0
    fi

    echo "Creo ConfigMap '$name' sul cluster destinazione..."
    debug "oc --context $DST_CONTEXT -n $NAMESPACE apply -f - ($name)"
    if ! printf '%s\n' "$json" | oc --context "$DST_CONTEXT" -n "$NAMESPACE" apply -f - >/dev/null; then
        echo "Errore durante la creazione di ConfigMap '$name'." >&2
        return 1
    fi
    echo "✔ ConfigMap '$name' creata sul cluster destinazione"
}

# ==========================================
# PARSING ARGOMENTI
# ==========================================
while getopts "s:d:n:Ryvh" opt; do
    case "$opt" in
        s) SRC_CONTEXT="$OPTARG" ;;
        d) DST_CONTEXT="$OPTARG" ;;
        n) NAMESPACE="$OPTARG" ;;
        R) REPLACE_REFS=true ;;
        y) SKIP_CONFIRM=true ;;
        v) DEBUG=true ;;
        h) usage ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))

if [[ $# -eq 0 ]]; then
    echo "Errore: specifica almeno un nome di ConfigMap." >&2
    echo "" >&2
    usage
fi

missing=()
[[ -z "$SRC_CONTEXT" ]] && missing+=("context sorgente (-s)")
[[ -z "$DST_CONTEXT" ]] && missing+=("context destinazione (-d)")
if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Errore: parametri mancanti:" >&2
    for m in "${missing[@]}"; do
        echo "  - $m" >&2
    done
    echo "" >&2
    usage
fi

NAMES=()
for name in "$@"; do
    duplicate=false
    if [[ ${#NAMES[@]} -gt 0 ]]; then
        for existing in "${NAMES[@]}"; do
            if [[ "$existing" == "$name" ]]; then
                duplicate=true
                break
            fi
        done
    fi
    if [[ "$duplicate" == "true" ]]; then
        echo "Nome duplicato ignorato: $name" >&2
        continue
    fi
    NAMES+=("$name")
done

# ==========================================
# ESECUZIONE
# ==========================================
require_commands oc jq

if [[ -z "$NAMESPACE" ]]; then
    resolve_namespace "$SRC_CONTEXT"
    echo "Namespace non specificato: uso '$NAMESPACE' (progetto corrente di $SRC_CONTEXT)"
fi

echo "============================================================"
echo "Migrazione ConfigMap: ${NAMES[*]}"
echo "  Namespace:      $NAMESPACE"
echo "  Sorgente:       $SRC_CONTEXT"
echo "  Destinazione:   $DST_CONTEXT"
echo "============================================================"
echo ""

check_cluster_access "$SRC_CONTEXT" "sorgente"
check_cluster_access "$DST_CONTEXT" "destinazione"

if ! oc --context "$DST_CONTEXT" get namespace "$NAMESPACE" &>/dev/null; then
    echo "Errore: il namespace '$NAMESPACE' non esiste sul cluster destinazione ($DST_CONTEXT)." >&2
    echo "Crealo con: oc --context $DST_CONTEXT new-project $NAMESPACE" >&2
    exit 1
fi
echo "✔ Namespace '$NAMESPACE' presente su entrambi i cluster"
echo ""

detect_src_patterns
detect_dst_patterns
build_replace_map
echo ""

for name in "${NAMES[@]}"; do
    if ! prepare_cm "$name"; then
        FAILED_NAMES+=("$name")
    fi
    echo ""
done

if [[ ${#READY_NAMES[@]} -eq 0 ]]; then
    echo "============================================================"
    echo "Riepilogo: 0 migrate, ${#FAILED_NAMES[@]} errori, ${#SKIPPED_NAMES[@]} saltate"
    if [[ ${#FAILED_NAMES[@]} -gt 0 ]]; then
        echo "Non migrate:"
        for name in "${FAILED_NAMES[@]}"; do
            echo "  - $name"
        done
    fi
    echo "============================================================"
    if [[ ${#FAILED_NAMES[@]} -gt 0 ]]; then exit 1; fi
    exit 0
fi

confirm_replacements

if [[ ${#READY_NAMES[@]} -eq 0 ]]; then
    echo ""
    echo "============================================================"
    echo "Riepilogo: 0 migrate, ${#FAILED_NAMES[@]} errori, ${#SKIPPED_NAMES[@]} saltate"
    if [[ ${#SKIPPED_NAMES[@]} -gt 0 ]]; then
        echo "Saltate:"
        for name in "${SKIPPED_NAMES[@]}"; do
            echo "  - $name"
        done
    fi
    echo "============================================================"
    exit 0
fi

echo "Analizzo i valori per riferimenti ai domini del cluster sorgente..."
for i in "${!READY_NAMES[@]}"; do
    collect_cluster_references "${READY_JSON[$i]}" "ConfigMap" "${READY_NAMES[$i]}" false
done

if [[ ${#CLUSTER_REF_WARNINGS[@]} -gt 0 ]]; then
    echo ""
    print_cluster_refs
    if [[ "$REPLACE_MAP_JSON" != "[]" ]]; then
        echo ""
        print_replace_map
        echo ""
        if ask_replace_refs; then
            echo "Sostituzione domini in corso..."
            for i in "${!READY_NAMES[@]}"; do
                READY_JSON[$i]=$(replace_domain_refs "${READY_JSON[$i]}" false)
            done
            CLUSTER_REF_WARNINGS=()
            for i in "${!READY_NAMES[@]}"; do
                collect_cluster_references "${READY_JSON[$i]}" "ConfigMap" "${READY_NAMES[$i]}" false
            done
            if [[ ${#CLUSTER_REF_WARNINGS[@]} -eq 0 ]]; then
                echo "✔ Tutti i riferimenti al cluster sorgente sono stati sostituiti."
            else
                echo "⚠ Alcuni riferimenti non sono stati sostituiti (pattern senza mapping)."
            fi
        fi
    else
        echo ""
        echo "Nessun mapping di sostituzione disponibile: i riferimenti andranno aggiornati manualmente."
    fi
else
    echo "✔ Nessun riferimento ai domini del cluster sorgente trovato."
fi

echo ""
if [[ "$SKIP_CONFIRM" != "true" ]]; then
    read -rp "Procedere con la migrazione di ${#READY_NAMES[@]} ConfigMap? [s/N] " confirm || true
    if [[ ! "$confirm" =~ ^[sySY]$ ]]; then
        echo "Operazione annullata."
        exit 0
    fi
fi

echo ""
ok_count=0
for i in "${!READY_NAMES[@]}"; do
    if apply_cm "${READY_NAMES[$i]}" "${READY_JSON[$i]}" "${READY_REPLACE[$i]}"; then
        (( ok_count++ )) || true
    else
        FAILED_NAMES+=("${READY_NAMES[$i]}")
    fi
    echo ""
done

echo "============================================================"
echo "Riepilogo: ${ok_count} migrate con successo (${#REPLACED_NAMES[@]} sostituite), ${#FAILED_NAMES[@]} errori, ${#SKIPPED_NAMES[@]} saltate"
if [[ ${#FAILED_NAMES[@]} -gt 0 ]]; then
    echo "Non migrate:"
    for name in "${FAILED_NAMES[@]}"; do
        echo "  - $name"
    done
fi
if [[ ${#SKIPPED_NAMES[@]} -gt 0 ]]; then
    echo "Saltate:"
    for name in "${SKIPPED_NAMES[@]}"; do
        echo "  - $name"
    done
fi
print_residual_warnings
echo "============================================================"

if [[ ${#FAILED_NAMES[@]} -gt 0 ]]; then
    exit 1
fi
