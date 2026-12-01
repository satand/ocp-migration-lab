#!/usr/bin/env bash
# Funzioni condivise dagli script migrate-*.
# Uso: source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
#
# Variabili globali usate: DEBUG, SRC_CONTEXT, DST_CONTEXT, NAMESPACE,
# SRC_PATTERNS, SRC_PATTERNS_JSON, SRC_DOMAINS, DST_DOMAINS, REPLACE_MAP_JSON,
# CLUSTER_REF_WARNINGS, REPLACE_REFS, SKIP_CONFIRM.

# ==========================================
# UTILITY GENERALI
# ==========================================
debug() {
    [[ "${DEBUG:-false}" == "true" ]] && echo "[DEBUG] $*" >&2
    return 0
}

# require_commands cmd [cmd ...]: esce se manca uno dei comandi.
require_commands() {
    local missing=() cmd
    for cmd in "$@"; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Errore: comandi mancanti: ${missing[*]}" >&2
        exit 1
    fi
}

check_cluster_access() {
    local context="$1" label="$2"
    debug "Verifico accesso al cluster '$context'"
    if ! oc --context "$context" whoami &>/dev/null; then
        echo "Errore: impossibile connettersi al cluster $label (context: $context)." >&2
        echo "Effettua il login e riprova." >&2
        exit 1
    fi
    local user
    user=$(oc --context "$context" whoami)
    echo "✔ Connesso a $label come '$user' (context: $context)"
}

# Imposta NAMESPACE al progetto corrente del context indicato.
resolve_namespace() {
    local context="$1"
    local ns
    if ! ns=$(oc --context "$context" project -q 2>/dev/null); then
        echo "Errore: impossibile leggere il progetto corrente del context '$context'." >&2
        echo "Specifica il namespace con -n." >&2
        exit 1
    fi
    ns="${ns//$'\r'/}"
    ns="${ns#"${ns%%[![:space:]]*}"}"
    ns="${ns%"${ns##*[![:space:]]}"}"
    if [[ -z "$ns" ]]; then
        echo "Errore: il context '$context' non ha un progetto corrente. Specificalo con -n." >&2
        exit 1
    fi
    NAMESPACE="$ns"
}

# ask_yes_no "domanda": true se l'utente risponde s/y. EOF o input vuoto = no.
ask_yes_no() {
    local ans=""
    read -rp "$1 [s/N] " ans || true
    [[ "$ans" =~ ^[sySY]$ ]]
}

# ==========================================
# SOSTITUZIONE SICURA DI RISORSE ESISTENTI
# ==========================================
# replace_resource <kind> <name> <json>
# Salva la risorsa esistente sul destinazione, la elimina e applica la nuova.
# Se l'apply fallisce, prova a ripristinare la versione salvata.
replace_resource() {
    local kind="$1" name="$2" json="$3"
    local backup

    if ! backup=$(oc --context "$DST_CONTEXT" -n "$NAMESPACE" get "$kind" "$name" -o json 2>/dev/null \
        | jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
                  .metadata.selfLink, .metadata.managedFields, .metadata.generation, .status)'); then
        echo "Errore: impossibile salvare una copia di $kind '$name' prima della sostituzione." >&2
        return 1
    fi

    debug "oc --context $DST_CONTEXT -n $NAMESPACE delete $kind $name"
    if ! oc --context "$DST_CONTEXT" -n "$NAMESPACE" delete "$kind" "$name" --wait=true >/dev/null; then
        echo "Errore durante l'eliminazione di $kind '$name' esistente." >&2
        return 1
    fi

    debug "oc --context $DST_CONTEXT -n $NAMESPACE apply -f - ($kind/$name)"
    if printf '%s\n' "$json" | oc --context "$DST_CONTEXT" -n "$NAMESPACE" apply -f - >/dev/null; then
        return 0
    fi

    echo "Errore durante la creazione di $kind '$name': ripristino la versione precedente..." >&2
    if printf '%s\n' "$backup" | oc --context "$DST_CONTEXT" -n "$NAMESPACE" create -f - >/dev/null; then
        echo "  ✔ Versione precedente di $kind '$name' ripristinata." >&2
    else
        echo "  ✘ Ripristino non riuscito: $kind '$name' non esiste più sul destinazione." >&2
        echo "    Copia salvata della versione precedente:" >&2
        printf '%s\n' "$backup" | sed 's/^/    /' >&2
    fi
    return 1
}

# ==========================================
# DOMINI DEL CLUSTER E RIFERIMENTI
# ==========================================

# Estrae i domini di un cluster. Output: "api_host|apps_domain|base_domain"
# (campi eventualmente vuoti; leggere con IFS='|' read -r host apps base).
#
# Il dominio base è ricavato solo dallo schema standard OpenShift (api.<base>),
# mai come suffisso comune tra API e apps domain: con un apps domain
# personalizzato quel suffisso può essere generico (es. "example.com") e
# verrebbe sostituito anche in host che non appartengono al cluster.
detect_cluster_domains() {
    local context="$1"
    local server host apps base

    server=$(oc config view --context "$context" --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
    host=$(printf '%s' "$server" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##; s#/.*##; s#:[0-9]+$##')
    apps=$(oc --context "$context" get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)

    base=""
    if [[ "$host" == api.* ]]; then
        base="${host#api.}"
    elif [[ -z "$host" && "$apps" == apps.* ]]; then
        base="${apps#apps.}"
    fi
    if [[ -z "$apps" && -n "$base" ]]; then
        debug "Apps domain non leggibile su '$context' (permessi?): dedotto apps.${base}"
        apps="apps.${base}"
    fi
    # Il base deve avere almeno 3 label (cluster.dominio.tld) per evitare
    # sostituzioni troppo ampie.
    if [[ -n "$base" ]]; then
        local dots="${base//[^.]/}"
        (( ${#dots} >= 2 )) || base=""
    fi

    printf '%s|%s|%s\n' "${host:-}" "${apps:-}" "${base:-}"
}

add_pattern() {
    local candidate="$1"
    local existing
    [[ -z "$candidate" || ${#candidate} -lt 3 ]] && return 0
    if [[ ${#SRC_PATTERNS[@]} -gt 0 ]]; then
        for existing in "${SRC_PATTERNS[@]}"; do
            [[ "$existing" == "$candidate" ]] && return 0
        done
    fi
    SRC_PATTERNS+=("$candidate")
}

detect_src_patterns() {
    local host apps base
    SRC_PATTERNS=()

    IFS='|' read -r host apps base <<< "$(detect_cluster_domains "$SRC_CONTEXT")"
    SRC_DOMAINS=("$host" "$apps" "$base")

    add_pattern "$host"
    add_pattern "$apps"
    add_pattern "$base"

    if [[ ${#SRC_PATTERNS[@]} -eq 0 ]]; then
        SRC_PATTERNS_JSON="[]"
        echo "Nessun pattern del cluster sorgente rilevato: il controllo dei riferimenti verrà saltato."
        return 0
    fi

    local sorted="" line
    sorted=$(printf '%s\n' "${SRC_PATTERNS[@]}" | awk '{ print length, $0 }' | sort -nr | cut -d' ' -f2-)
    SRC_PATTERNS=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && SRC_PATTERNS+=("$line")
    done <<< "$sorted"

    SRC_PATTERNS_JSON=$(printf '%s\n' "${SRC_PATTERNS[@]}" | jq -R . | jq -s .)
    echo "Pattern del cluster sorgente: $(printf '%s, ' "${SRC_PATTERNS[@]}" | sed 's/, $//')"
    debug "SRC_PATTERNS_JSON=$SRC_PATTERNS_JSON"
}

detect_dst_patterns() {
    local host apps base
    IFS='|' read -r host apps base <<< "$(detect_cluster_domains "$DST_CONTEXT")"
    DST_DOMAINS=("$host" "$apps" "$base")

    if [[ -n "$host" || -n "$apps" || -n "$base" ]]; then
        # shellcheck disable=SC2086 # word splitting voluto: salta i campi vuoti
        echo "Pattern del cluster destinazione: $(printf '%s, ' $host $apps $base | sed 's/, $//')"
    fi
}

# Costruisce REPLACE_MAP_JSON accoppiando i domini omologhi dei due cluster.
# Richiede detect_src_patterns e detect_dst_patterns già eseguiti.
build_replace_map() {
    REPLACE_MAP_JSON="[]"
    [[ "$SRC_PATTERNS_JSON" == "[]" ]] && return 0

    local src_host="${SRC_DOMAINS[0]:-}" src_apps="${SRC_DOMAINS[1]:-}" src_base="${SRC_DOMAINS[2]:-}"
    local dst_host="${DST_DOMAINS[0]:-}" dst_apps="${DST_DOMAINS[1]:-}" dst_base="${DST_DOMAINS[2]:-}"

    REPLACE_MAP_JSON=$(jq -n \
        --arg sa "$src_apps" --arg da "$dst_apps" \
        --arg sh "$src_host" --arg dh "$dst_host" \
        --arg sb "$src_base" --arg db "$dst_base" '
        [ {src:$sa, dst:$da}, {src:$sh, dst:$dh}, {src:$sb, dst:$db} ]
        | map(select(.src != "" and .dst != "" and .src != .dst))
        | sort_by(-(.src | length))
    ')
    debug "REPLACE_MAP_JSON=$REPLACE_MAP_JSON"
}

# collect_cluster_references <json> <tipo> <nome> <decode:true|false>
# Aggiunge a CLUSTER_REF_WARNINGS le chiavi di .data che contengono pattern sorgente.
collect_cluster_references() {
    local json="$1" rtype="$2" rname="$3" decode="$4"
    [[ "$SRC_PATTERNS_JSON" == "[]" ]] && return 0

    local out row
    if ! out=$(jq -c \
        --argjson patterns "$SRC_PATTERNS_JSON" \
        --argjson decode "$decode" \
        --arg rtype "$rtype" \
        --arg rname "$rname" '
            .data // {}
            | to_entries[]
            | .key as $k
            | (if $decode then (.value | try @base64d catch empty) else (.value // empty) end) as $v
            | select($v != "")
            | first($patterns[] as $p | select($v | contains($p)) | $p) as $p
            | select($p != null)
            | {
                type: $rtype,
                name: $rname,
                key: $k,
                pattern: $p,
                value: (
                    ($v | gsub("\n"; " ") | gsub("\r"; " ")) as $flat
                    | if ($flat | length) > 120 then $flat[0:117] + "..." else $flat end
                )
              }
        ' <<< "$json"); then
        echo "Errore: scansione riferimenti non riuscita per $rtype '$rname'." >&2
        return 0
    fi

    while IFS= read -r row; do
        [[ -n "$row" ]] && CLUSTER_REF_WARNINGS+=("$row")
    done <<< "$out"
    return 0
}

# replace_domain_refs <json> <decode:true|false>
# Sostituzione letterale (non regex) dei domini sorgente con quelli destinazione.
replace_domain_refs() {
    local json="$1" decode="$2"
    [[ "$REPLACE_MAP_JSON" == "[]" ]] && printf '%s' "$json" && return 0

    printf '%s\n' "$json" | jq --argjson map "$REPLACE_MAP_JSON" --argjson decode "$decode" '
        def replace_all: reduce $map[] as $m (.; split($m.src) | join($m.dst));
        if $decode then
            .data //= {} | .data |= with_entries(
                .value |= (. as $b64 | try (($b64 | @base64d) | replace_all | @base64) catch $b64)
            )
        else
            .data //= {} | .data |= with_entries(.value |= replace_all)
        end
    '
}

print_cluster_refs() {
    local row
    [[ ${#CLUSTER_REF_WARNINGS[@]} -eq 0 ]] && return 0
    echo "⚠ Riferimenti al cluster sorgente rilevati:"
    for row in "${CLUSTER_REF_WARNINGS[@]}"; do
        printf '%s\n' "$row" | jq -r '
            "  \(.type) '\''\(.name)'\'', chiave '\''\(.key)'\'':",
            "      \(.value)",
            "      (pattern: \(.pattern))"
        '
    done
}

print_residual_warnings() {
    [[ ${#CLUSTER_REF_WARNINGS[@]} -eq 0 ]] && return 0
    echo ""
    print_cluster_refs
    echo ""
    echo "Verifica e aggiorna manualmente questi valori sul cluster destinazione."
}

print_replace_map() {
    [[ "$REPLACE_MAP_JSON" == "[]" ]] && return 0
    echo "Mapping di sostituzione domini:"
    printf '%s\n' "$REPLACE_MAP_JSON" | jq -r '.[] | "  \(.src) → \(.dst)"'
}

ask_replace_refs() {
    if [[ "$REPLACE_REFS" == "true" ]]; then
        echo "Sostituzione automatica dei riferimenti di dominio attiva (-R)."
        return 0
    fi
    if [[ "$SKIP_CONFIRM" == "true" || ! -t 0 ]]; then
        echo "Riferimenti di dominio lasciati inalterati (usa -R per sostituirli automaticamente)."
        return 1
    fi
    ask_yes_no "Sostituire i riferimenti al dominio sorgente con quello destinazione?"
}
