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

# Immagine usata per i pod temporanei di copia dati
RSYNC_POD_IMAGE="${RSYNC_POD_IMAGE:-registry.access.redhat.com/ubi9/ubi-minimal:latest}"

# Driver CSI considerati "share di rete" (lista separata da spazi)
NETWORK_CSI_DRIVERS="${NETWORK_CSI_DRIVERS:-nfs.csi.k8s.io smb.csi.k8s.io}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Risorse temporanee da ripulire all'uscita
CLEANUP_ITEMS=()
TEMP_DIR=""

# Stato share di rete (popolato da inspect_source_pv)
SHARE_MODE=false
SRC_PV_NAME=""
SRC_PV_JSON=""
SHARE_KIND=""
SHARE_DESC=""
SECRET_REFS=()
SECRETS_TO_MIGRATE=()
SECRETS_PRESENT=()
REPLACE_PV=false
PATCH_SRC_RECLAIM=false
SRC_RECLAIM_POLICY=""
DST_PV_JSON=""
COPY_DATA_REQUESTED=false

# ==========================================
# FUNZIONI
# ==========================================
usage() {
    cat <<EOF
Uso: $0 [OPZIONI] <pvc-name>

Migra un PersistentVolumeClaim da un cluster OpenShift sorgente a uno destinazione.
Nome, namespace, dimensioni, access mode, label e annotazioni non cluster-specifiche
vengono preservati. Se il PVC esiste già sul destinazione, viene chiesta conferma
per sostituirlo (con -y la sostituzione è automatica).

La StorageClass di destinazione viene risolta in questo ordine:
override esplicito (-c), mapping file (-m), stessa SC del sorgente. Se la SC
scelta non esiste sul cluster destinazione, lo script chiede quale usare
(oppure termina con errore se è attivo -y).

Share di rete (NFS, SMB/CIFS):
Se il PV legato al PVC sorgente punta a una share di rete (spec.nfs oppure
un driver CSI elencato in NETWORK_CSI_DRIVERS), sul destinazione viene creato
un PV statico con la stessa configurazione (server/path, volumeHandle,
mountOptions, secret ref), con reclaimPolicy Retain e pre-legato al PVC.
In questo caso:
  - la StorageClass risolta (-c / -m / sorgente) viene applicata a PV e PVC;
  - i secret referenziati dal PV (es. SMB) mancanti sul destinazione vengono
    migrati prima tramite migrate-secret.sh;
  - il PV sorgente viene portato a reclaimPolicy Retain, per evitare che la
    cancellazione del PVC sorgente elimini i dati condivisi;
  - se il PV esiste già sul destinazione viene sostituito (previa conferma);
  - la copia dati (-C) viene ignorata, perché i due cluster usano la stessa share.
Permessi richiesti: get/patch pv sul sorgente, create/delete pv sul destinazione.

Opzioni:
  -s <context>    Context oc/kubectl del cluster sorgente (obbligatorio)
  -d <context>    Context oc/kubectl del cluster destinazione (obbligatorio)
  -n <namespace>  Namespace del PVC
                  (default: progetto corrente del context sorgente)
  -c <sc>         StorageClass da usare sul cluster destinazione
                  (ha precedenza sul mapping e sulla SC del sorgente)
  -m <file>       File di mapping StorageClass (formato: sc-sorgente=sc-destinazione)
                  (ha precedenza su SC_MAPPING_FILE)
  -C              Copia anche il contenuto (dati) del PVC tramite pod temporanei
  -y              Salta la conferma interattiva
  -v              Modalità debug
  -h              Mostra questo messaggio di aiuto

Variabili d'ambiente:
  SRC_CONTEXT       Alternativa a -s
  DST_CONTEXT       Alternativa a -d
  SC_MAPPING_FILE   File di mapping StorageClass, alternativa a -m
  RSYNC_POD_IMAGE   Immagine per i pod temporanei di copia dati
                    (default: registry.access.redhat.com/ubi9/ubi-minimal:latest)
  NETWORK_CSI_DRIVERS Driver CSI considerati share di rete, separati da spazi
                    (default: nfs.csi.k8s.io smb.csi.k8s.io)

Esempi:
  # Migra solo la definizione del PVC (namespace = progetto corrente del context sorgente)
  $0 -s cluster-a -d cluster-b my-pvc

  # Namespace esplicito
  $0 -s cluster-a -d cluster-b -n my-project my-pvc

  # Migra con copia dati e StorageClass diversa sul destinazione
  $0 -s cluster-a -d cluster-b -n my-project -c managed-nfs-storage -C my-pvc

  # Mapping StorageClass per migrazioni batch (una coppia per riga: sorgente=destinazione)
  $0 -s cluster-a -d cluster-b -n my-project -m mapping-sc.txt -y my-pvc

  # Stesso mapping letto dall'ambiente (SRC_CONTEXT e DST_CONTEXT già impostati)
  SC_MAPPING_FILE=mapping-sc.txt $0 -n my-project -y my-pvc

  # Senza conferma interattiva (per scripting)
  $0 -s cluster-a -d cluster-b -n my-project -y my-pvc
EOF
    exit 1
}

cleanup() {
    local exit_code=$?

    for item in "${CLEANUP_ITEMS[@]:-}"; do
        [[ -z "$item" ]] && continue
        IFS='|' read -r type context namespace name <<< "$item"
        case "$type" in
            pod)
                echo "Pulizia: elimino pod temporaneo '$name' (context: $context, ns: $namespace)" >&2
                oc --context "$context" -n "$namespace" delete pod "$name" \
                    --grace-period=0 --force 2>/dev/null || true
                ;;
        esac
    done

    if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
        debug "Pulizia: rimuovo directory temporanea $TEMP_DIR"
        rm -rf "$TEMP_DIR"
    fi

    return "$exit_code"
}

trap cleanup EXIT

# Cerca nel mapping file la SC di destinazione corrispondente a src_sc.
# Formato riga: sc-sorgente=sc-destinazione. Righe vuote e commenti (#) ignorati.
# Stampa la SC di destinazione, oppure stringa vuota se non c'è corrispondenza.
load_sc_mapping() {
    local mapping_file="$1" src_sc="$2"
    local line key value

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        [[ "$line" != *=* ]] && continue

        key="${line%%=*}"
        value="${line#*=}"
        key="${key#"${key%%[![:space:]]*}"}"
        key="${key%"${key##*[![:space:]]}"}"
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"

        if [[ "$key" == "$src_sc" ]]; then
            echo "$value"
            return 0
        fi
    done < "$mapping_file"

    echo ""
}

# Elenca le StorageClass del cluster: una riga "nome|true" oppure "nome|false".
list_storage_classes() {
    local context="$1"
    oc --context "$context" get sc -o json | jq -r '
        .items[]
        | .metadata.name as $name
        | (
            .metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true"
            or .metadata.annotations["storageclass.beta.kubernetes.io/is-default-class"] == "true"
          ) as $is_default
        | "\($name)|\(if $is_default then "true" else "false" end)"
    '
}

print_storage_classes() {
    local prefix="$1"
    shift
    local line name is_default
    for line in "$@"; do
        IFS='|' read -r name is_default <<< "$line"
        if [[ "$is_default" == "true" ]]; then
            echo "${prefix}${name} (default)" >&2
        else
            echo "${prefix}${name}" >&2
        fi
    done
}

# Risolve la StorageClass di destinazione e la scrive in RESOLVED_SC.
# Priorità: override -c, mapping -m, SC originale del PVC.
# Se la SC non esiste sul destinazione, chiede all'utente (o esce se -y / non interattivo).
resolve_storage_class() {
    local dst_context="$1" src_sc="$2" dst_sc_override="$3" mapping_file="$4"
    local candidate="" mapped=""

    if [[ -n "$dst_sc_override" ]]; then
        candidate="$dst_sc_override"
        echo "StorageClass: override esplicito '$candidate'"
    elif [[ -n "$mapping_file" && -n "$src_sc" ]]; then
        mapped=$(load_sc_mapping "$mapping_file" "$src_sc")
        if [[ -n "$mapped" ]]; then
            candidate="$mapped"
            echo "StorageClass: mapping '$src_sc' -> '$candidate'"
        fi
    fi

    if [[ -z "$candidate" ]]; then
        if [[ -n "$src_sc" ]]; then
            candidate="$src_sc"
            echo "StorageClass: stessa del sorgente '$candidate'"
        else
            if [[ "$SHARE_MODE" == "true" ]]; then
                echo "StorageClass: non specificata sul PVC, PV e PVC statici verranno creati senza classe"
            else
                echo "StorageClass: non specificata sul PVC, verrà usata la default del cluster destinazione"
            fi
            RESOLVED_SC=""
            return 0
        fi
    fi

    debug "Verifico esistenza della StorageClass '$candidate' su $dst_context"
    if oc --context "$dst_context" get sc "$candidate" -o name &>/dev/null; then
        RESOLVED_SC="$candidate"
        return 0
    fi

    local sc_out=""
    if ! sc_out=$(list_storage_classes "$dst_context"); then
        echo "Errore: impossibile elencare le StorageClass sul cluster destinazione." >&2
        exit 1
    fi

    local sc_lines=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && sc_lines+=("$line")
    done <<< "$sc_out"

    echo "La StorageClass '$candidate' non esiste sul cluster destinazione." >&2

    if [[ ${#sc_lines[@]} -eq 0 ]]; then
        echo "Errore: non ci sono StorageClass disponibili sul cluster destinazione." >&2
        exit 1
    fi

    if [[ "$SKIP_CONFIRM" == "true" || ! -t 0 ]]; then
        echo "Errore: impossibile procedere senza una StorageClass valida." >&2
        echo "StorageClass disponibili:" >&2
        print_storage_classes "  - " "${sc_lines[@]}"
        exit 1
    fi

    echo "StorageClass disponibili:" >&2
    local i=1
    local names=()
    local name is_default
    for line in "${sc_lines[@]}"; do
        IFS='|' read -r name is_default <<< "$line"
        names+=("$name")
        if [[ "$is_default" == "true" ]]; then
            echo "  ${i}) ${name} (default)" >&2
        else
            echo "  ${i}) ${name}" >&2
        fi
        ((i++))
    done

    local choice
    while true; do
        read -rp "Seleziona [1-${#names[@]}]: " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#names[@]} )); then
            RESOLVED_SC="${names[$((choice - 1))]}"
            echo "StorageClass selezionata: $RESOLVED_SC"
            return 0
        fi
        echo "Selezione non valida." >&2
    done
}

# Annotazioni specifiche del cluster sorgente da rimuovere
CLUSTER_ANNOTATIONS=(
    "pv.kubernetes.io/bind-completed"
    "pv.kubernetes.io/bound-by-controller"
    "volume.beta.kubernetes.io/storage-provisioner"
    "volume.kubernetes.io/storage-provisioner"
    "volume.kubernetes.io/selected-node"
    "kubectl.kubernetes.io/last-applied-configuration"
)

# Legge il PVC sorgente grezzo e lo scrive in SRC_PVC_RAW.
fetch_source_pvc() {
    local context="$1" namespace="$2" pvc_name="$3"

    debug "Esporto PVC '$pvc_name' da namespace '$namespace' (context: $context)"

    if ! SRC_PVC_RAW=$(oc --context "$context" -n "$namespace" get pvc "$pvc_name" -o json 2>/dev/null); then
        echo "Errore: PVC '$pvc_name' non trovato nel namespace '$namespace' sul cluster sorgente." >&2
        exit 1
    fi
}

# Rimuove dal JSON del PVC i campi specifici del cluster sorgente.
clean_pvc_json() {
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
            .metadata.annotations["pv.kubernetes.io/bind-completed"],
            .metadata.annotations["pv.kubernetes.io/bound-by-controller"],
            .metadata.annotations["volume.beta.kubernetes.io/storage-provisioner"],
            .metadata.annotations["volume.kubernetes.io/storage-provisioner"],
            .metadata.annotations["volume.kubernetes.io/selected-node"],
            .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"],
            .spec.volumeName,
            .status
        )
        | if (.metadata.annotations // {} | length) == 0 then del(.metadata.annotations) else . end
    '
}

# ------------------------------------------
# Share di rete
# ------------------------------------------

is_network_csi_driver() {
    local driver="$1" d
    for d in $NETWORK_CSI_DRIVERS; do
        [[ "$d" == "$driver" ]] && return 0
    done
    return 1
}

# Ispeziona il PV legato al PVC sorgente. Se è una share di rete imposta
# SHARE_MODE=true e popola SRC_PV_*, SHARE_KIND, SHARE_DESC, SECRET_REFS.
inspect_source_pv() {
    local context="$1" namespace="$2" pvc_raw="$3"

    SRC_PV_NAME=$(printf '%s\n' "$pvc_raw" | jq -r '.spec.volumeName // empty')
    if [[ -z "$SRC_PV_NAME" ]]; then
        debug "PVC sorgente senza volumeName (non Bound): nessuna ispezione del PV"
        return 0
    fi

    debug "Ispeziono il PV sorgente '$SRC_PV_NAME'"
    if ! SRC_PV_JSON=$(oc --context "$context" get pv "$SRC_PV_NAME" -o json 2>/dev/null); then
        echo "⚠ Impossibile leggere il PV '$SRC_PV_NAME' sul cluster sorgente (permessi?)." >&2
        echo "  Procedo come PVC standard, senza rilevamento delle share di rete." >&2
        SRC_PV_JSON=""
        return 0
    fi

    local nfs_server csi_driver
    nfs_server=$(printf '%s\n' "$SRC_PV_JSON" | jq -r '.spec.nfs.server // empty')
    csi_driver=$(printf '%s\n' "$SRC_PV_JSON" | jq -r '.spec.csi.driver // empty')

    if [[ -n "$nfs_server" ]]; then
        SHARE_KIND="nfs"
        SHARE_DESC=$(printf '%s\n' "$SRC_PV_JSON" | jq -r '"NFS \(.spec.nfs.server):\(.spec.nfs.path)"')
    elif [[ -n "$csi_driver" ]] && is_network_csi_driver "$csi_driver"; then
        SHARE_KIND="csi:${csi_driver}"
        SHARE_DESC=$(printf '%s\n' "$SRC_PV_JSON" | jq -r '
            .spec.csi as $c
            | ($c.volumeAttributes // {}) as $a
            | ( $a.source
                // (if $a.server then "\($a.server):\($a.share // "")" else null end)
                // "n/d" ) as $loc
            | "CSI \($c.driver) (\($loc), handle \($c.volumeHandle))"
        ')
    else
        debug "PV '$SRC_PV_NAME' non è una share di rete riconosciuta"
        SRC_PV_JSON=""
        return 0
    fi

    SHARE_MODE=true
    SRC_RECLAIM_POLICY=$(printf '%s\n' "$SRC_PV_JSON" | jq -r '.spec.persistentVolumeReclaimPolicy // "Delete"')

    local refs line
    refs=$(printf '%s\n' "$SRC_PV_JSON" | jq -r --arg ns "$namespace" '
        (.spec.csi // {})
        | to_entries[]
        | select(.key | endswith("SecretRef"))
        | .value
        | select(.name != null and .name != "")
        | "\(if (.namespace // "") == "" then $ns else .namespace end)|\(.name)"
    ' | sort -u)
    SECRET_REFS=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && SECRET_REFS+=("$line")
    done <<< "$refs"
    return 0
}

# Verifica i secret referenziati dal PV: presenti sul destinazione, da migrare,
# oppure errore (namespace assente sul destinazione o secret assente sul sorgente).
check_share_secrets() {
    local src_context="$1" dst_context="$2"
    local ref ns name
    [[ ${#SECRET_REFS[@]} -eq 0 ]] && return 0

    for ref in "${SECRET_REFS[@]}"; do
        IFS='|' read -r ns name <<< "$ref"
        if ! oc --context "$dst_context" get namespace "$ns" &>/dev/null; then
            echo "Errore: il namespace '$ns' del secret '$name' (usato dal PV) non esiste sul destinazione." >&2
            echo "Crealo con: oc --context $dst_context new-project $ns" >&2
            exit 1
        fi
        if oc --context "$dst_context" -n "$ns" get secret "$name" &>/dev/null; then
            SECRETS_PRESENT+=("$ref")
        elif oc --context "$src_context" -n "$ns" get secret "$name" &>/dev/null; then
            SECRETS_TO_MIGRATE+=("$ref")
        else
            echo "Errore: il secret '$ns/$name' usato dal PV non esiste né sul sorgente né sul destinazione." >&2
            exit 1
        fi
    done
}

# Verifica se il PV esiste già sul destinazione e chiede conferma per sostituirlo.
check_dest_pv() {
    local dst_context="$1" pv_name="$2"
    oc --context "$dst_context" get pv "$pv_name" &>/dev/null || return 0

    if [[ "$SKIP_CONFIRM" == "true" ]]; then
        REPLACE_PV=true
        echo "⚠ Il PV '$pv_name' esiste già sul destinazione: verrà sostituito (-y)."
        return 0
    fi

    if [[ ! -t 0 ]]; then
        echo "Errore: il PV '$pv_name' esiste già sul destinazione e la sessione non è interattiva." >&2
        echo "Usa -y per confermarne esplicitamente la sostituzione." >&2
        exit 1
    fi

    if ask_yes_no "Il PV '$pv_name' esiste già sul destinazione. Sostituire?"; then
        REPLACE_PV=true
    else
        echo "Operazione annullata."
        exit 0
    fi
}

# Costruisce il JSON del PV statico per il destinazione a partire da SRC_PV_JSON.
build_dest_pv() {
    local namespace="$1" pvc_name="$2" sc="$3"
    printf '%s\n' "$SRC_PV_JSON" | jq \
        --arg ns "$namespace" --arg pvc "$pvc_name" --arg sc "$sc" '
        del(
            .metadata.uid,
            .metadata.resourceVersion,
            .metadata.creationTimestamp,
            .metadata.selfLink,
            .metadata.managedFields,
            .metadata.generation,
            .metadata.ownerReferences,
            .metadata.finalizers,
            .metadata.annotations["pv.kubernetes.io/provisioned-by"],
            .metadata.annotations["pv.kubernetes.io/bound-by-controller"],
            .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"],
            .spec.claimRef,
            .spec.nodeAffinity,
            .status
        )
        | if (.metadata.annotations // {} | length) == 0 then del(.metadata.annotations) else . end
        | .spec.persistentVolumeReclaimPolicy = "Retain"
        | .spec.storageClassName = $sc
        | .spec.claimRef = {
            apiVersion: "v1",
            kind: "PersistentVolumeClaim",
            namespace: $ns,
            name: $pvc
          }
    '
}

patch_pv_retain() {
    local context="$1" pv_name="$2"
    debug "oc --context $context patch pv $pv_name (reclaimPolicy=Retain)"
    oc --context "$context" patch pv "$pv_name" --type=merge \
        -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' >/dev/null
}

migrate_share_secrets() {
    local ref ns name
    [[ ${#SECRETS_TO_MIGRATE[@]} -eq 0 ]] && return 0

    local migrate_secret="$SCRIPT_DIR/migrate-secret.sh"
    if [[ ! -x "$migrate_secret" ]]; then
        echo "Errore: $migrate_secret non trovato o non eseguibile." >&2
        exit 1
    fi

    local extra=()
    [[ "$DEBUG" == "true" ]] && extra+=("-v")

    for ref in "${SECRETS_TO_MIGRATE[@]}"; do
        IFS='|' read -r ns name <<< "$ref"
        echo ""
        echo "--- Migro il secret '$ns/$name' usato dal PV ---"
        if ! "$migrate_secret" -s "$SRC_CONTEXT" -d "$DST_CONTEXT" -n "$ns" -y ${extra[@]+"${extra[@]}"} "$name"; then
            echo "Errore: migrazione del secret '$ns/$name' non riuscita." >&2
            exit 1
        fi
        if ! oc --context "$DST_CONTEXT" -n "$ns" get secret "$name" &>/dev/null; then
            echo "Errore: il secret '$ns/$name' non risulta presente sul destinazione dopo la migrazione." >&2
            echo "(migrate-secret.sh con -y salta i secret di tipo gestito dal cluster)" >&2
            exit 1
        fi
        echo "✔ Secret '$ns/$name' disponibile sul destinazione"
    done
}

wait_pvc_bound() {
    local context="$1" namespace="$2" pvc_name="$3" timeout="${4:-60}"
    echo "Attendo il binding del PVC (timeout: ${timeout}s)..."
    if oc --context "$context" -n "$namespace" wait pvc/"$pvc_name" \
        --for=jsonpath='{.status.phase}'=Bound --timeout="${timeout}s" &>/dev/null; then
        echo "✔ PVC '$pvc_name' Bound al PV '$SRC_PV_NAME'"
    else
        echo "⚠ Il PVC '$pvc_name' non risulta Bound entro ${timeout}s." >&2
        echo "  Verifica con: oc --context $context -n $namespace describe pvc $pvc_name" >&2
    fi
}

check_pvc_in_use() {
    local context="$1" namespace="$2" pvc_name="$3"
    local pods
    pods=$(oc --context "$context" -n "$namespace" get pods -o json 2>/dev/null | \
        jq -r --arg pvc "$pvc_name" '
            .items[]
            | select(.status.phase != "Succeeded" and .status.phase != "Failed")
            | select(.spec.volumes[]? .persistentVolumeClaim.claimName == $pvc)
            | .metadata.name
        ' 2>/dev/null) || true

    if [[ -n "$pods" ]]; then
        echo "" >&2
        echo "⚠ Attenzione: il PVC '$pvc_name' è montato da pod attivi:" >&2
        echo "$pods" | sed 's/^/    /' >&2
        echo "  Se il PVC è RWO, i pod temporanei di copia dati potrebbero non avviarsi." >&2
        echo "  Considera di scalare a zero i deployment che lo usano." >&2
        echo "" >&2
        return 1
    fi
    return 0
}

wait_for_pod() {
    local context="$1" namespace="$2" pod_name="$3" timeout="${4:-180}"
    echo "  Attendo che il pod '$pod_name' sia pronto (timeout: ${timeout}s)..." >&2
    if ! oc --context "$context" -n "$namespace" wait pod/"$pod_name" \
        --for=condition=Ready --timeout="${timeout}s" >/dev/null 2>&1; then
        echo "Errore: il pod '$pod_name' non è diventato Ready entro ${timeout}s." >&2
        echo "Verifica con: oc --context $context -n $namespace describe pod $pod_name" >&2
        return 1
    fi
}

# Calcola il nome del pod temporaneo (max 63 caratteri, senza '-' finali).
temp_pod_name() {
    local pvc_name="$1" pod_suffix="$2"
    local safe_name pod_name
    safe_name=$(echo "$pvc_name" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g')
    pod_name="migrate-${pod_suffix}-${safe_name}"
    pod_name="${pod_name:0:63}"
    pod_name="${pod_name%"${pod_name##*[!-]}"}"
    printf '%s' "$pod_name"
}

# Crea il pod temporaneo e attende che sia Ready.
# Va chiamata nella shell corrente (non in $(...)) così che CLEANUP_ITEMS
# venga aggiornato e il trap di uscita possa eliminare il pod.
create_temp_pod() {
    local context="$1" namespace="$2" pvc_name="$3" pod_name="$4"

    debug "Creo pod temporaneo '$pod_name' (context: $context, ns: $namespace, image: $RSYNC_POD_IMAGE)"

    cat <<EOF | oc --context "$context" -n "$namespace" apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: ${pod_name}
  namespace: ${namespace}
  labels:
    app.kubernetes.io/managed-by: migrate-pvc
spec:
  containers:
  - name: data
    image: ${RSYNC_POD_IMAGE}
    command: ["sleep", "infinity"]
    volumeMounts:
    - name: data
      mountPath: /data
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: ${pvc_name}
  restartPolicy: Never
EOF

    CLEANUP_ITEMS+=("pod|${context}|${namespace}|${pod_name}")
    wait_for_pod "$context" "$namespace" "$pod_name"
}

delete_temp_pod() {
    local context="$1" namespace="$2" pod_name="$3"
    local i
    echo "  Elimino pod temporaneo '$pod_name' (context: $context)" >&2
    oc --context "$context" -n "$namespace" delete pod "$pod_name" --wait=true >/dev/null 2>&1 || \
        echo "  ⚠ Impossibile eliminare il pod '$pod_name': rimuovilo manualmente." >&2
    for i in "${!CLEANUP_ITEMS[@]}"; do
        [[ "${CLEANUP_ITEMS[$i]}" == "pod|${context}|${namespace}|${pod_name}" ]] && unset "CLEANUP_ITEMS[$i]"
    done
    return 0
}

copy_pvc_data() {
    local src_context="$1" dst_context="$2" namespace="$3" pvc_name="$4"

    TEMP_DIR=$(mktemp -d "/tmp/migrate-pvc-XXXXXX")
    debug "Directory temporanea per i dati: $TEMP_DIR"

    echo ""
    echo "--- Fase 1/4: Creo pod temporaneo sul cluster sorgente ---"
    local src_pod
    src_pod=$(temp_pod_name "$pvc_name" "src")
    create_temp_pod "$src_context" "$namespace" "$pvc_name" "$src_pod"
    echo "  ✔ Pod sorgente pronto: $src_pod" >&2

    echo ""  >&2
    echo "--- Fase 2/4: Copio dati dal cluster sorgente al bastion ---" >&2
    debug "oc --context $src_context -n $namespace rsync ${src_pod}:/data/ $TEMP_DIR/"
    oc --context "$src_context" -n "$namespace" rsync "${src_pod}:/data/" "${TEMP_DIR}/"
    local data_size
    data_size=$(du -sh "$TEMP_DIR" 2>/dev/null | cut -f1)
    echo "  ✔ Dati scaricati sul bastion ($data_size)" >&2
    delete_temp_pod "$src_context" "$namespace" "$src_pod"

    echo "" >&2
    echo "--- Fase 3/4: Creo pod temporaneo sul cluster destinazione ---" >&2
    local dst_pod
    dst_pod=$(temp_pod_name "$pvc_name" "dst")
    create_temp_pod "$dst_context" "$namespace" "$pvc_name" "$dst_pod"
    echo "  ✔ Pod destinazione pronto: $dst_pod" >&2

    echo "" >&2
    echo "--- Fase 4/4: Carico dati sul cluster destinazione ---" >&2
    debug "oc --context $dst_context -n $namespace rsync $TEMP_DIR/ ${dst_pod}:/data/"
    oc --context "$dst_context" -n "$namespace" rsync "${TEMP_DIR}/" "${dst_pod}:/data/"
    echo "  ✔ Dati trasferiti al cluster destinazione" >&2
    delete_temp_pod "$dst_context" "$namespace" "$dst_pod"
}

# ==========================================
# PARSING ARGOMENTI
# ==========================================
PVC_NAMESPACE=""
DST_SC=""
SC_MAPPING_FILE="${SC_MAPPING_FILE:-}"
COPY_DATA=false
SKIP_CONFIRM=false

while getopts "s:d:n:c:m:Cvyh" opt; do
    case "$opt" in
        s) SRC_CONTEXT="$OPTARG" ;;
        d) DST_CONTEXT="$OPTARG" ;;
        n) PVC_NAMESPACE="$OPTARG" ;;
        c) DST_SC="$OPTARG" ;;
        m) SC_MAPPING_FILE="$OPTARG" ;;
        C) COPY_DATA=true ;;
        v) DEBUG="true" ;;
        y) SKIP_CONFIRM=true ;;
        h) usage ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))

PVC_NAME="${1:-}"

# Validazione parametri obbligatori
missing=()
[[ -z "$SRC_CONTEXT" ]] && missing+=("context sorgente (-s)")
[[ -z "$DST_CONTEXT" ]] && missing+=("context destinazione (-d)")
[[ -z "$PVC_NAME" ]] && missing+=("nome PVC (argomento posizionale)")

if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Errore: parametri mancanti:" >&2
    for m in "${missing[@]}"; do
        echo "  - $m" >&2
    done
    echo "" >&2
    usage
fi

if [[ -n "$SC_MAPPING_FILE" && ! -f "$SC_MAPPING_FILE" ]]; then
    echo "Errore: file di mapping '$SC_MAPPING_FILE' non trovato." >&2
    exit 1
fi

# ==========================================
# ESECUZIONE
# ==========================================
require_commands oc jq

if [[ -z "$PVC_NAMESPACE" ]]; then
    resolve_namespace "$SRC_CONTEXT"
    PVC_NAMESPACE="$NAMESPACE"
    echo "Namespace non specificato: uso '$PVC_NAMESPACE' (progetto corrente di $SRC_CONTEXT)"
fi

echo "============================================================"
echo "Migrazione PVC: $PVC_NAME"
echo "  Namespace:      $PVC_NAMESPACE"
echo "  Sorgente:       $SRC_CONTEXT"
echo "  Destinazione:   $DST_CONTEXT"
[[ -n "$DST_SC" ]] && echo "  StorageClass:   $DST_SC (override)"
[[ -n "$SC_MAPPING_FILE" ]] && echo "  Mapping SC:     $SC_MAPPING_FILE"
[[ "$COPY_DATA" == "true" ]] && echo "  Copia dati:     SÌ"
echo "============================================================"
echo ""

check_cluster_access "$SRC_CONTEXT" "sorgente"
check_cluster_access "$DST_CONTEXT" "destinazione"

# Verifica che il namespace esista sul cluster destinazione
if ! oc --context "$DST_CONTEXT" get namespace "$PVC_NAMESPACE" &>/dev/null; then
    echo "Errore: il namespace '$PVC_NAMESPACE' non esiste sul cluster destinazione ($DST_CONTEXT)." >&2
    echo "Crealo con: oc --context $DST_CONTEXT new-project $PVC_NAMESPACE" >&2
    exit 1
fi
echo "✔ Namespace '$PVC_NAMESPACE' presente su entrambi i cluster"

# Verifica se il PVC esiste già sul destinazione
REPLACE_PVC=false
if oc --context "$DST_CONTEXT" -n "$PVC_NAMESPACE" get pvc "$PVC_NAME" &>/dev/null; then
    if [[ "$SKIP_CONFIRM" == "true" ]]; then
        REPLACE_PVC=true
        echo "⚠ Il PVC '$PVC_NAME' esiste già sul destinazione: verrà sostituito (-y)."
    elif [[ ! -t 0 ]]; then
        echo "Errore: il PVC '$PVC_NAME' esiste già sul destinazione e la sessione non è interattiva." >&2
        echo "La sostituzione cancella il volume e i suoi dati: usa -y per confermarla esplicitamente." >&2
        exit 1
    else
        ans=""
        read -rp "Il PVC '$PVC_NAME' esiste già sul destinazione. Sostituire? [s/N] " ans || true
        if [[ "$ans" =~ ^[sySY]$ ]]; then
            REPLACE_PVC=true
        else
            echo "Operazione annullata."
            exit 0
        fi
    fi
    if [[ "$REPLACE_PVC" == "true" ]]; then
        echo "⚠ Attenzione: la sostituzione eliminerà il PVC e il volume associato sul destinazione."
    fi
fi

# Esporta e pulisci il PVC
echo ""
echo "Esporto PVC dal cluster sorgente..."
SRC_PVC_RAW=""
fetch_source_pvc "$SRC_CONTEXT" "$PVC_NAMESPACE" "$PVC_NAME"
CLEAN_PVC=$(clean_pvc_json "$SRC_PVC_RAW")

# Ispezione del PV sorgente: share di rete?
inspect_source_pv "$SRC_CONTEXT" "$PVC_NAMESPACE" "$SRC_PVC_RAW"
if [[ "$SHARE_MODE" == "true" ]]; then
    echo "✔ Il PV sorgente '$SRC_PV_NAME' punta a una share di rete: $SHARE_DESC"
    echo "  Sul destinazione verrà creato un PV statico con la stessa configurazione."
    if printf '%s\n' "$SRC_PV_JSON" | jq -e '.spec.nodeAffinity != null' &>/dev/null; then
        echo "⚠ Il PV sorgente ha una nodeAffinity (riferita ai nodi del sorgente): verrà rimossa." >&2
    fi
    if [[ "$COPY_DATA" == "true" ]]; then
        COPY_DATA_REQUESTED=true
        COPY_DATA=false
        echo "ℹ Copia dati disattivata: il PV punta a una share di rete condivisa."
    fi
    [[ "$SRC_RECLAIM_POLICY" != "Retain" ]] && PATCH_SRC_RECLAIM=true
    check_share_secrets "$SRC_CONTEXT" "$DST_CONTEXT"
    check_dest_pv "$DST_CONTEXT" "$SRC_PV_NAME"
fi

SRC_SC=$(echo "$CLEAN_PVC" | jq -r '.spec.storageClassName // empty')
RESOLVED_SC=""
resolve_storage_class "$DST_CONTEXT" "$SRC_SC" "$DST_SC" "$SC_MAPPING_FILE"

if [[ "$SHARE_MODE" == "true" ]]; then
    # PV e PVC devono avere la stessa storageClassName ("" se non risolta,
    # altrimenti l'admission assegnerebbe la SC di default al PVC).
    CLEAN_PVC=$(echo "$CLEAN_PVC" | jq --arg sc "$RESOLVED_SC" --arg pv "$SRC_PV_NAME" '
        .spec.storageClassName = $sc | .spec.volumeName = $pv
    ')
    DST_PV_JSON=$(build_dest_pv "$PVC_NAMESPACE" "$PVC_NAME" "$RESOLVED_SC")
elif [[ -n "$RESOLVED_SC" ]]; then
    CLEAN_PVC=$(echo "$CLEAN_PVC" | jq --arg sc "$RESOLVED_SC" '.spec.storageClassName = $sc')
else
    CLEAN_PVC=$(echo "$CLEAN_PVC" | jq 'del(.spec.storageClassName)')
fi

# Estrai info per il riepilogo
PVC_SC=$(echo "$CLEAN_PVC" | jq -r '
    if .spec.storageClassName == "" then "(nessuna)" else (.spec.storageClassName // "(default)") end
')
PVC_SIZE=$(echo "$CLEAN_PVC" | jq -r '.spec.resources.requests.storage // "N/A"')
PVC_ACCESS=$(echo "$CLEAN_PVC" | jq -r '.spec.accessModes | join(", ")')
PVC_LABELS=$(echo "$CLEAN_PVC" | jq -r '
    if (.metadata.labels // {} | length) > 0
    then [.metadata.labels | to_entries[] | "\(.key)=\(.value)"] | join(", ")
    else "(nessuna)"
    end
')

echo ""
echo "PVC da creare sul cluster destinazione:"
echo "  Nome:            $PVC_NAME"
echo "  Namespace:       $PVC_NAMESPACE"
echo "  StorageClass:    $PVC_SC"
echo "  Dimensione:      $PVC_SIZE"
echo "  Access Modes:    $PVC_ACCESS"
echo "  Labels:          $PVC_LABELS"
if [[ "$SHARE_MODE" == "true" ]]; then
    pv_note="statico, Retain"
    [[ "$REPLACE_PV" == "true" ]] && pv_note+=", sostituisce l'esistente"
    echo "  Tipo volume:     share di rete — $SHARE_DESC"
    echo "  PV:              $SRC_PV_NAME ($pv_note)"
    if [[ ${#SECRETS_TO_MIGRATE[@]} -gt 0 ]]; then
        for ref in "${SECRETS_TO_MIGRATE[@]}"; do
            echo "  Secret:          ${ref/|//} (da migrare)"
        done
    fi
    if [[ ${#SECRETS_PRESENT[@]} -gt 0 ]]; then
        for ref in "${SECRETS_PRESENT[@]}"; do
            echo "  Secret:          ${ref/|//} (già presente)"
        done
    fi
    if [[ "$PATCH_SRC_RECLAIM" == "true" ]]; then
        echo "  PV sorgente:     reclaimPolicy $SRC_RECLAIM_POLICY → Retain (verrà modificata)"
    fi
    [[ "$COPY_DATA_REQUESTED" == "true" ]] && echo "  Copia dati:      disattivata (share condivisa)"
fi
echo ""

if [[ "$DEBUG" == "true" ]]; then
    echo "[DEBUG] Definizione PVC pulita:" >&2
    echo "$CLEAN_PVC" | jq . >&2
    echo "" >&2
    if [[ "$SHARE_MODE" == "true" ]]; then
        echo "[DEBUG] Definizione PV destinazione:" >&2
        echo "$DST_PV_JSON" | jq . >&2
        echo "" >&2
    fi
fi

# Con copia dati, verifica prima di creare il PVC se il sorgente è montato da pod attivi
if [[ "$COPY_DATA" == "true" ]]; then
    if ! check_pvc_in_use "$SRC_CONTEXT" "$PVC_NAMESPACE" "$PVC_NAME"; then
        if [[ "$SKIP_CONFIRM" != "true" ]]; then
            confirm=""
            read -rp "Continuare comunque? [s/N] " confirm || true
            if [[ ! "$confirm" =~ ^[sySY]$ ]]; then
                echo "Operazione annullata."
                exit 0
            fi
        fi
    fi
fi

# Conferma interattiva
if [[ "$SKIP_CONFIRM" != "true" ]]; then
    confirm=""
    read -rp "Procedere con la migrazione? [s/N] " confirm || true
    if [[ ! "$confirm" =~ ^[sySY]$ ]]; then
        echo "Operazione annullata."
        exit 0
    fi
fi

# Preparazione share di rete: protezione PV sorgente e secret
if [[ "$SHARE_MODE" == "true" ]]; then
    if [[ "$PATCH_SRC_RECLAIM" == "true" ]]; then
        echo ""
        echo "Imposto reclaimPolicy Retain sul PV sorgente '$SRC_PV_NAME'..."
        if ! patch_pv_retain "$SRC_CONTEXT" "$SRC_PV_NAME"; then
            echo "Errore: impossibile modificare la reclaimPolicy del PV sorgente." >&2
            echo "Nessuna modifica è stata applicata al cluster destinazione." >&2
            exit 1
        fi
        echo "✔ PV sorgente protetto (Retain)"
    fi
    migrate_share_secrets
fi

# Crea (o sostituisci) il PVC sul cluster destinazione
echo ""
if [[ "$REPLACE_PVC" == "true" ]]; then
    if [[ "$SHARE_MODE" == "true" ]]; then
        # Se il PVC esistente è legato al PV che stiamo per ricreare, lo
        # proteggiamo prima: la cancellazione non deve mai toccare la share.
        existing_pv=$(oc --context "$DST_CONTEXT" -n "$PVC_NAMESPACE" get pvc "$PVC_NAME" \
            -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)
        if [[ -n "$existing_pv" && "$existing_pv" == "$SRC_PV_NAME" ]]; then
            if ! patch_pv_retain "$DST_CONTEXT" "$existing_pv"; then
                echo "Errore: impossibile impostare Retain sul PV '$existing_pv' del destinazione." >&2
                exit 1
            fi
        fi
    fi
    echo "Elimino PVC esistente sul cluster destinazione..."
    if ! oc --context "$DST_CONTEXT" -n "$PVC_NAMESPACE" delete pvc "$PVC_NAME" --wait=true 2>/dev/null; then
        echo "Errore durante l'eliminazione del PVC '$PVC_NAME' esistente." >&2
        exit 1
    fi
    echo "✔ PVC eliminato, ricreo..."
fi

if [[ "$SHARE_MODE" == "true" ]]; then
    if [[ "$REPLACE_PV" == "true" ]]; then
        echo "Elimino PV esistente '$SRC_PV_NAME' sul cluster destinazione..."
        if ! patch_pv_retain "$DST_CONTEXT" "$SRC_PV_NAME"; then
            echo "Errore: impossibile impostare Retain sul PV '$SRC_PV_NAME' prima della cancellazione." >&2
            exit 1
        fi
        if ! oc --context "$DST_CONTEXT" delete pv "$SRC_PV_NAME" --wait=true >/dev/null; then
            echo "Errore durante l'eliminazione del PV '$SRC_PV_NAME' esistente." >&2
            exit 1
        fi
        echo "✔ PV eliminato (i dati sulla share non sono stati toccati), ricreo..."
    fi
    echo "Creo PV statico '$SRC_PV_NAME' sul cluster destinazione..."
    if ! echo "$DST_PV_JSON" | oc --context "$DST_CONTEXT" apply -f - >/dev/null; then
        echo "Errore durante la creazione del PV '$SRC_PV_NAME'." >&2
        exit 1
    fi
    echo "✔ PV '$SRC_PV_NAME' creato sul cluster destinazione"
fi

echo "Creo PVC sul cluster destinazione..."
echo "$CLEAN_PVC" | oc --context "$DST_CONTEXT" -n "$PVC_NAMESPACE" apply -f - >/dev/null
if [[ "$REPLACE_PVC" == "true" ]]; then
    echo "✔ PVC '$PVC_NAME' sostituito sul cluster destinazione"
else
    echo "✔ PVC '$PVC_NAME' creato sul cluster destinazione"
fi

if [[ "$SHARE_MODE" == "true" ]]; then
    wait_pvc_bound "$DST_CONTEXT" "$PVC_NAMESPACE" "$PVC_NAME"
fi

# Copia dati (opzionale)
if [[ "$COPY_DATA" == "true" ]]; then
    echo ""
    echo "============================================================"
    echo "Avvio copia dati"
    echo "============================================================"

    copy_pvc_data "$SRC_CONTEXT" "$DST_CONTEXT" "$PVC_NAMESPACE" "$PVC_NAME"
fi

# Riepilogo finale
echo ""
echo "============================================================"
echo "✔ Migrazione completata con successo!"
echo "  PVC '$PVC_NAME' disponibile su $DST_CONTEXT (ns: $PVC_NAMESPACE)"
[[ "$COPY_DATA" == "true" ]] && echo "  Dati copiati: SÌ"
if [[ "$SHARE_MODE" == "true" ]]; then
    echo "  Share di rete:  $SHARE_DESC (PV '$SRC_PV_NAME', Retain)"
    echo ""
    echo "⚠ La raggiungibilità della share dai nodi del destinazione (rete, firewall,"
    echo "  export/ACL) non è stata verificata: controllala montando il PVC in un pod."
fi
echo "============================================================"
