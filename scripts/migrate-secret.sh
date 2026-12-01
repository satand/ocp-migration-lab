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
FORCE_ALL=false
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
Uso: $0 [OPZIONI] <secret-name> [secret-name ...]

Migra uno o più Secret da un cluster OpenShift sorgente a uno destinazione.
Nome, namespace, dati, tipo, label e annotazioni non cluster-specifiche vengono preservati.

I Secret gestiti dal cluster (service-account-token, dockercfg, dockerconfigjson)
vengono segnalati e, senza -a, non migrati in modalità non interattiva.
In modalità interattiva viene chiesta conferma per ciascuno.

Se un Secret esiste già sul cluster destinazione, viene chiesta conferma
per sostituirlo (cancellazione e ricreazione). Con -y la sostituzione è automatica.

Opzioni:
  -s <context>    Context oc/kubectl del cluster sorgente (obbligatorio)
  -d <context>    Context oc/kubectl del cluster destinazione (obbligatorio)
  -n <namespace>  Namespace dei Secret
                  (default: progetto corrente del context sorgente)
  -a              Forza la migrazione anche dei Secret gestiti dal cluster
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
  $0 -s cluster-a -d cluster-b my-secret
  $0 -s cluster-a -d cluster-b -n my-project secret-a secret-b
  $0 -s cluster-a -d cluster-b -a -y builder-dockercfg-xxxxx
  $0 -s cluster-a -d cluster-b -R -y secret-a secret-b
EOF
    exit 1
}

is_cluster_managed_secret() {
    case "$1" in
        kubernetes.io/service-account-token|kubernetes.io/dockercfg|kubernetes.io/dockerconfigjson)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

clean_secret_json() {
    printf '%s\n' "$1" | jq '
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
            .metadata.annotations["kubernetes.io/service-account.name"],
            .metadata.annotations["kubernetes.io/service-account.uid"],
            .status
        )
        | if (.metadata.annotations // {} | length) == 0 then del(.metadata.annotations) else . end
    '
}

resource_summary() {
    local json="$1"
    local data_count stype labels
    data_count=$(printf '%s\n' "$json" | jq -r '(.data // {}) | length')
    stype=$(printf '%s\n' "$json" | jq -r '.type // "Opaque"')
    labels=$(printf '%s\n' "$json" | jq -r '
        if (.metadata.labels // {} | length) > 0
        then [.metadata.labels | to_entries[] | "\(.key)=\(.value)"] | join(", ")
        else "(nessuna)"
        end
    ')
    echo "  tipo: $stype, chiavi data: $data_count, labels: $labels"
}

prepare_secret() {
    local name="$1"
    local raw clean stype exists_on_dst=false

    if oc --context "$DST_CONTEXT" -n "$NAMESPACE" get secret "$name" &>/dev/null; then
        exists_on_dst=true
    fi

    echo "Esporto Secret '$name' dal cluster sorgente..."
    debug "Esporto Secret '$name' da namespace '$NAMESPACE' (context: $SRC_CONTEXT)"
    if ! raw=$(oc --context "$SRC_CONTEXT" -n "$NAMESPACE" get secret "$name" -o json 2>/dev/null); then
        echo "Errore: Secret '$name' non trovato nel namespace '$NAMESPACE' sul cluster sorgente." >&2
        return 1
    fi

    stype=$(printf '%s\n' "$raw" | jq -r '.type // "Opaque"')
    if is_cluster_managed_secret "$stype"; then
        echo "⚠ Il Secret '$name' è di tipo '$stype' (gestito dal cluster)." >&2
        if [[ "$FORCE_ALL" == "true" ]]; then
            echo "  Migrazione forzata (-a)." >&2
        elif [[ "$SKIP_CONFIRM" == "true" || ! -t 0 ]]; then
            echo "  Saltato. Usa -a per forzare la migrazione." >&2
            SKIPPED_NAMES+=("$name")
            return 0
        else
            local confirm
            read -rp "  Vuoi migrare comunque questo Secret? [s/N] " confirm || true
            if [[ ! "$confirm" =~ ^[sySY]$ ]]; then
                echo "  Saltato." >&2
                SKIPPED_NAMES+=("$name")
                return 0
            fi
        fi
    fi

    if ! clean=$(clean_secret_json "$raw"); then
        echo "Errore: impossibile pulire il Secret '$name'." >&2
        return 1
    fi

    echo "Secret '$name'"
    resource_summary "$clean"
    if [[ "$exists_on_dst" == "true" ]]; then
        echo "  ⚠ Esiste già sul cluster destinazione"
    fi

    if [[ "$DEBUG" == "true" ]]; then
        echo "[DEBUG] Definizione Secret pulita (valori oscurati):" >&2
        printf '%s\n' "$clean" | jq '
            if .data then .data |= with_entries(.value = "***") else . end
            | if .stringData then .stringData |= with_entries(.value = "***") else . end
        ' >&2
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
            echo "⚠ Il Secret '$name' esiste già: verrà sostituito."
            continue
        fi
        read -rp "Il Secret '$name' esiste già sul destinazione. Sostituire? [s/N] " ans || true
        if [[ "$ans" =~ ^[sySY]$ ]]; then
            echo "⚠ Attenzione: la sostituzione eliminerà e ricreerà il Secret '$name'."
        else
            echo "  Saltato."
            SKIPPED_NAMES+=("$name")
            unset "READY_NAMES[$i]" "READY_JSON[$i]" "READY_REPLACE[$i]"
        fi
    done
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

apply_secret() {
    local name="$1" json="$2" do_replace="$3"

    if [[ "$do_replace" == "true" ]]; then
        echo "Sostituisco Secret '$name' sul cluster destinazione (eliminazione e ricreazione)..."
        replace_resource secret "$name" "$json" || return 1
        echo "✔ Secret '$name' sostituito sul cluster destinazione"
        REPLACED_NAMES+=("$name")
        return 0
    fi

    echo "Creo Secret '$name' sul cluster destinazione..."
    debug "oc --context $DST_CONTEXT -n $NAMESPACE apply -f - ($name)"
    if ! printf '%s\n' "$json" | oc --context "$DST_CONTEXT" -n "$NAMESPACE" apply -f - >/dev/null; then
        echo "Errore durante la creazione di Secret '$name'." >&2
        return 1
    fi
    echo "✔ Secret '$name' creato sul cluster destinazione"
}

# ==========================================
# PARSING ARGOMENTI
# ==========================================
while getopts "s:d:n:aRyvh" opt; do
    case "$opt" in
        s) SRC_CONTEXT="$OPTARG" ;;
        d) DST_CONTEXT="$OPTARG" ;;
        n) NAMESPACE="$OPTARG" ;;
        a) FORCE_ALL=true ;;
        R) REPLACE_REFS=true ;;
        y) SKIP_CONFIRM=true ;;
        v) DEBUG=true ;;
        h) usage ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))

if [[ $# -eq 0 ]]; then
    echo "Errore: specifica almeno un nome di Secret." >&2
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
echo "Migrazione Secret: ${NAMES[*]}"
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
    if ! prepare_secret "$name"; then
        FAILED_NAMES+=("$name")
    fi
    echo ""
done

if [[ ${#READY_NAMES[@]} -eq 0 ]]; then
    echo "============================================================"
    echo "Riepilogo: 0 migrati, ${#FAILED_NAMES[@]} errori, ${#SKIPPED_NAMES[@]} saltati"
    if [[ ${#FAILED_NAMES[@]} -gt 0 ]]; then
        echo "Non migrati:"
        for name in "${FAILED_NAMES[@]}"; do
            echo "  - $name"
        done
    fi
    if [[ ${#SKIPPED_NAMES[@]} -gt 0 ]]; then
        echo "Saltati:"
        for name in "${SKIPPED_NAMES[@]}"; do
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
    echo "Riepilogo: 0 migrati, ${#FAILED_NAMES[@]} errori, ${#SKIPPED_NAMES[@]} saltati"
    if [[ ${#SKIPPED_NAMES[@]} -gt 0 ]]; then
        echo "Saltati:"
        for name in "${SKIPPED_NAMES[@]}"; do
            echo "  - $name"
        done
    fi
    echo "============================================================"
    exit 0
fi

echo "Analizzo i valori per riferimenti ai domini del cluster sorgente..."
for i in "${!READY_NAMES[@]}"; do
    collect_cluster_references "${READY_JSON[$i]}" "Secret" "${READY_NAMES[$i]}" true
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
                READY_JSON[$i]=$(replace_domain_refs "${READY_JSON[$i]}" true)
            done
            CLUSTER_REF_WARNINGS=()
            for i in "${!READY_NAMES[@]}"; do
                collect_cluster_references "${READY_JSON[$i]}" "Secret" "${READY_NAMES[$i]}" true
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
    read -rp "Procedere con la migrazione di ${#READY_NAMES[@]} Secret? [s/N] " confirm || true
    if [[ ! "$confirm" =~ ^[sySY]$ ]]; then
        echo "Operazione annullata."
        exit 0
    fi
fi

echo ""
ok_count=0
for i in "${!READY_NAMES[@]}"; do
    if apply_secret "${READY_NAMES[$i]}" "${READY_JSON[$i]}" "${READY_REPLACE[$i]}"; then
        (( ok_count++ )) || true
    else
        FAILED_NAMES+=("${READY_NAMES[$i]}")
    fi
    echo ""
done

echo "============================================================"
echo "Riepilogo: ${ok_count} migrati con successo (${#REPLACED_NAMES[@]} sostituiti), ${#FAILED_NAMES[@]} errori, ${#SKIPPED_NAMES[@]} saltati"
if [[ ${#FAILED_NAMES[@]} -gt 0 ]]; then
    echo "Non migrati:"
    for name in "${FAILED_NAMES[@]}"; do
        echo "  - $name"
    done
fi
if [[ ${#SKIPPED_NAMES[@]} -gt 0 ]]; then
    echo "Saltati:"
    for name in "${SKIPPED_NAMES[@]}"; do
        echo "  - $name"
    done
fi
print_residual_warnings
echo "============================================================"

if [[ ${#FAILED_NAMES[@]} -gt 0 ]]; then
    exit 1
fi
