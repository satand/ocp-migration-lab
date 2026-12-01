#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# ==========================================
# CONFIGURAZIONE DI DEFAULT
# ==========================================
SRC_CONTEXT="${SRC_CONTEXT:-}"
DST_CONTEXT="${DST_CONTEXT:-}"
DEBUG="${DEBUG:-false}"

NAMESPACE=""
SKIP_CONFIRM=false
SRC_APPS_DOMAIN="${SRC_APPS_DOMAIN:-}"
DST_APPS_DOMAIN="${DST_APPS_DOMAIN:-}"
DST_EXT_CERT_SUPPORTED=false
DST_INGRESS_CONTROLLERS_JSON=""
DST_NS_LABELS_JSON="{}"
ROUTER_SA_NAMESPACE="openshift-ingress"
ROUTER_SA_NAME="router"

READY_ITEMS=()
BLOCKED_ITEMS=()
FAILED_NAMES=()
SKIPPED_NAMES=()

# ==========================================
# FUNZIONI
# ==========================================
usage() {
    cat <<EOF
Uso: $0 [OPZIONI] <route-name> [route-name ...]

Migra una o più Route da un cluster OpenShift sorgente a uno destinazione,
insieme ai Service referenziati (spec.to e spec.alternateBackends) se non
esistono già sul destinazione.
Se una Route esiste già sul destinazione, viene chiesta conferma per
sostituirla. Con -y la sostituzione è automatica; senza terminale
interattivo e senza -y la route viene saltata.

Lo script copia la route così com'è: i problemi già presenti sul sorgente
(es. certificato scaduto o che non copre l'hostname) vengono segnalati come
avvisi ma non bloccano la migrazione. Blocca solo ciò che la migrazione
romperebbe:
  - hostname di default OpenShift: viene rimosso e il destinazione ne genera
    uno nuovo; se la route ha un certificato che copriva il vecchio host ma
    non copre il nuovo, la route viene bloccata

Se la route usa spec.tls.externalCertificate (certificato in un Secret TLS):
  - il Secret viene copiato sul destinazione se non esiste già
  - vengono creati Role e RoleBinding che permettono al router
    (${ROUTER_SA_NAMESPACE}:${ROUTER_SA_NAME}) di leggere solo quel Secret
  - il cluster destinazione deve supportare il campo externalCertificate

Avvisi per ciò che potrebbe non funzionare sul destinazione:
  - reencrypt con destinationCACertificate firmato dal service-ca del sorgente
  - annotation cert-manager / cert-utils-operator senza Issuer o Secret
    corrispondenti sul destinazione
  - nessun IngressController del destinazione che selezioni la route (sharding)

Opzioni:
  -s <context>    Context oc/kubectl del cluster sorgente (obbligatorio)
  -d <context>    Context oc/kubectl del cluster destinazione (obbligatorio)
  -n <namespace>  Namespace
                  (default: progetto corrente del context sorgente)
  -y              Salta la conferma interattiva
  -v              Modalità debug
  -h              Mostra questo messaggio di aiuto

Variabili d'ambiente:
  SRC_CONTEXT       Alternativa a -s
  DST_CONTEXT       Alternativa a -d
  SRC_APPS_DOMAIN   Dominio apps del sorgente (salta il rilevamento automatico)
  DST_APPS_DOMAIN   Dominio apps del destinazione (salta il rilevamento automatico)

Esempi:
  $0 -s cluster-a -d cluster-b web-route
  $0 -s cluster-a -d cluster-b -n my-project web api
  $0 -s cluster-a -d cluster-b -y web-route
EOF
    exit 1
}

check_dependencies() {
    local missing=()
    for cmd in oc jq; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Errore: comandi mancanti: ${missing[*]}" >&2
        exit 1
    fi
    if ! command -v openssl &>/dev/null; then
        echo "⚠ 'openssl' non trovato: le route con certificato esterno non potranno essere validate." >&2
    fi
}

# detect_apps_domain <context> <namespace>
# Stampa "dominio|fonte". Fonti, in ordine di affidabilità:
#   ingress-config, ingresscontroller, route-generata, api-url (solo dedotto)
detect_apps_domain() {
    local context="$1" ns="$2"
    local domain api_server api_host

    domain=$(oc --context "$context" get ingresses.config.openshift.io cluster \
        -o jsonpath='{.spec.domain}' 2>/dev/null || true)
    if [[ -n "$domain" ]]; then
        printf '%s|ingress-config' "$domain"
        return 0
    fi

    domain=$(oc --context "$context" -n openshift-ingress-operator get ingresscontroller default \
        -o jsonpath='{.status.domain}' 2>/dev/null || true)
    if [[ -n "$domain" ]]; then
        printf '%s|ingresscontroller' "$domain"
        return 0
    fi

    # Una route con hostname generato ha la forma <nome>-<namespace>.<dominio>.
    domain=$(oc --context "$context" -n "$ns" get routes -o json 2>/dev/null | jq -r '
        [.items[]
         | select(.metadata.annotations["openshift.io/host.generated"] == "true")
         | (.metadata.name + "-" + .metadata.namespace + ".") as $prefix
         | select((.spec.host // "") | startswith($prefix))
         | .spec.host[($prefix | length):]
        ] | first // empty' 2>/dev/null || true)
    if [[ -n "$domain" ]]; then
        printf '%s|route-generata' "$domain"
        return 0
    fi

    api_server=$(oc config view --context "$context" --minify \
        -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
    api_host=$(printf '%s' "$api_server" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##; s#/.*##; s#:[0-9]+$##')
    if [[ "$api_host" == api.* ]]; then
        printf '%s|api-url' "apps.${api_host#api.}"
        return 0
    fi
    printf '|'
}

# resolve_apps_domain <ruolo> <context> <nome variabile>
# Valorizza la variabile (se non già impostata dall'utente) e stampa la fonte.
resolve_apps_domain() {
    local role="$1" context="$2" var="$3"
    local current="${!var}" detected domain origin

    if [[ -n "$current" ]]; then
        echo "Dominio apps ${role}: ${current} (impostato dall'utente)"
        return 0
    fi

    detected=$(detect_apps_domain "$context" "$NAMESPACE")
    domain="${detected%%|*}"
    origin="${detected#*|}"
    printf -v "$var" '%s' "$domain"

    case "$origin" in
        api-url)
            echo "⚠ Dominio apps ${role}: ${domain} DEDOTTO dall'URL dell'API (configurazione ingress non leggibile)."
            echo "  Se il cluster usa un dominio apps personalizzato, imposta la variabile ${var} e rilancia."
            ;;
        "")
            echo "⚠ Dominio apps ${role}: non rilevato. Gli hostname di default non potranno essere riconosciuti."
            echo "  Imposta la variabile ${var} e rilancia."
            ;;
        *)
            echo "Dominio apps ${role}: ${domain} (da ${origin})"
            ;;
    esac
}

host_ends_with_domain() {
    local host="$1" domain="$2"
    [[ -n "$domain" && -n "$host" ]] || return 1
    [[ "$host" == "$domain" || "$host" == *".${domain}" ]]
}

analyze_cert() {
    local pem="$1"
    if ! command -v openssl &>/dev/null; then
        echo '{"issuer":"openssl non disponibile","notBefore":"N/A","notAfter":"N/A","sans":[],"wildcard":false,"parseable":false}'
        return 0
    fi

    local issuer not_before not_after san_raw san_list wildcard

    issuer=$(printf '%s' "$pem" | openssl x509 -noout -issuer 2>/dev/null | sed 's/^issuer= *//' || echo "N/A")
    not_before=$(printf '%s' "$pem" | openssl x509 -noout -startdate 2>/dev/null | sed 's/^notBefore=//' || echo "N/A")
    not_after=$(printf '%s' "$pem" | openssl x509 -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || echo "N/A")

    san_raw=$(printf '%s' "$pem" | openssl x509 -noout -ext subjectAltName 2>/dev/null \
        | grep -oE 'DNS:[^, ]+' | sed 's/DNS://g' | tr '\n' ',' | sed 's/,$//' || true)

    if [[ -z "$san_raw" ]]; then
        local cn
        cn=$(printf '%s' "$pem" | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*CN *= *//p' | sed 's/,.*//' || true)
        if [[ -n "$cn" ]]; then
            san_list=$(printf '%s' "$cn" | jq -R . | jq -s .)
            if printf '%s' "$cn" | grep -q '^\*\.'; then
                wildcard="true"
            else
                wildcard="false"
            fi
        else
            san_list="[]"
            wildcard="false"
        fi
    else
        san_list=$(printf '%s' "$san_raw" | tr ',' '\n' | sed 's/^ *//' | jq -R . | jq -s .)
        if printf '%s' "$san_raw" | grep -q '\*\.'; then
            wildcard="true"
        else
            wildcard="false"
        fi
    fi

    jq -n \
        --arg issuer "$issuer" \
        --arg notBefore "$not_before" \
        --arg notAfter "$not_after" \
        --argjson sans "$san_list" \
        --argjson wildcard "$wildcard" \
        '{issuer: $issuer, notBefore: $notBefore, notAfter: $notAfter, sans: $sans, wildcard: $wildcard, parseable: true}'
}

cert_covers_host() {
    local host="$1" sans_json="$2"
    printf '%s' "$sans_json" | jq -e --arg host "$host" '
        # Una wildcard copre un solo livello: *.example.com copre a.example.com
        # ma non example.com né a.b.example.com.
        any(.[];
            ascii_downcase as $san
            | ($host | ascii_downcase) as $h
            | if ($san | startswith("*.")) then
                ($san[1:]) as $suffix
                | ($h | endswith($suffix))
                  and (($h[: ($h | length) - ($suffix | length)]) as $label
                       | ($label | length) > 0 and ($label | contains(".") | not))
              else
                $san == $h
              end
        )
    ' >/dev/null
}

cert_is_expired() {
    local not_after="$1"
    local epoch now
    epoch=$(date -d "$not_after" +%s 2>/dev/null || date -j -f "%b %d %T %Y %Z" "$not_after" +%s 2>/dev/null || true)
    if [[ -z "$epoch" ]]; then
        return 2
    fi
    now=$(date +%s)
    [[ "$now" -gt "$epoch" ]]
}

# route_served_on_dst <labels_json>
# 0 = almeno un IngressController del destinazione seleziona la route,
# 1 = nessuno la seleziona, 2 = non verificabile (permessi insufficienti).
route_served_on_dst() {
    local labels="$1"
    [[ -n "$DST_INGRESS_CONTROLLERS_JSON" ]] || return 2
    printf '%s' "$DST_INGRESS_CONTROLLERS_JSON" | jq -e \
        --argjson rl "$labels" --argjson nl "$DST_NS_LABELS_JSON" '
        def sel_match($l):
            ((.matchLabels // {}) | to_entries | all(.value == $l[.key]))
            and ((.matchExpressions // []) | all(
                if .operator == "In" then ($l[.key] as $v | $v != null and ((.values // []) | index($v)) != null)
                elif .operator == "NotIn" then ($l[.key] as $v | $v == null or ((.values // []) | index($v)) == null)
                elif .operator == "Exists" then ($l | has(.key))
                elif .operator == "DoesNotExist" then ($l | has(.key) | not)
                else false end));
        any(.items[];
            ((.spec.routeSelector // {}) | sel_match($rl))
            and ((.spec.namespaceSelector // {}) | sel_match($nl)))
    ' >/dev/null
}

# validate_cert_pem <pem> <host> <host_bound> <dest_host>
# Valida un certificato PEM per la route. Imposta status, reason e action e
# aggiunge elementi a warnings: sono variabili local del chiamante (decide_route).
# I problemi già presenti sul sorgente (scadenza, host attuale non coperto)
# producono solo avvisi; blocca solo se la migrazione rompe il certificato.
validate_cert_pem() {
    local pem="$1" host="$2" host_bound="$3" dest_host="$4"

    if ! command -v openssl &>/dev/null; then
        if [[ "$host_bound" == true ]]; then
            status="blocked"
            reason="l'hostname di default cambierà sul destinazione e openssl non è disponibile per verificare se il certificato copre il nuovo host"
            action="Installa openssl e rilancia la migrazione"
        else
            warnings+=("certificato non verificato: openssl non disponibile")
        fi
        return 0
    fi

    local cert_info sans not_after expired_rc=0 covers_src=true
    cert_info=$(analyze_cert "$pem")
    sans=$(printf '%s' "$cert_info" | jq -c '.sans')
    not_after=$(printf '%s' "$cert_info" | jq -r '.notAfter')

    cert_is_expired "$not_after" || expired_rc=$?
    if [[ "$expired_rc" -eq 2 ]]; then
        warnings+=("impossibile leggere la scadenza del certificato (notAfter: ${not_after})")
    elif [[ "$expired_rc" -eq 0 ]]; then
        warnings+=("certificato già scaduto sul sorgente (scaduto il ${not_after})")
    fi

    if [[ -n "$host" ]] && ! cert_covers_host "$host" "$sans"; then
        covers_src=false
        warnings+=("il certificato già sul sorgente non copre l'hostname '${host}'")
    fi

    if [[ "$host_bound" == true && "$covers_src" == true ]]; then
        if [[ -z "$dest_host" ]] || ! cert_covers_host "$dest_host" "$sans"; then
            status="blocked"
            reason="l'hostname di default '${host}' cambierà sul destinazione${dest_host:+ (nuovo host: ${dest_host})} e il certificato non copre il nuovo host"
            action="Usa un hostname personalizzato già coperto dal certificato, oppure emetti un certificato per il nuovo hostname"
        fi
    fi
}

# Decide se la route può essere migrata. Stampa un oggetto JSON.
decide_route() {
    local route_json="$1" src_domain="$2" dst_domain="$3" ext_secret_json="${4:-}"
    local name host svc cert ext_secret host_bound=false dest_host status reason action dns_action drop_host
    local services_json termination dest_ca
    local -a warnings=()

    name=$(printf '%s' "$route_json" | jq -r '.metadata.name')
    host=$(printf '%s' "$route_json" | jq -r '.spec.host // empty')
    svc=$(printf '%s' "$route_json" | jq -r '.spec.to.name // empty')
    cert=$(printf '%s' "$route_json" | jq -r '.spec.tls.certificate // empty')
    ext_secret=$(printf '%s' "$route_json" | jq -r '.spec.tls.externalCertificate.name // empty')
    termination=$(printf '%s' "$route_json" | jq -r '.spec.tls.termination // empty')
    dest_ca=$(printf '%s' "$route_json" | jq -r '.spec.tls.destinationCACertificate // empty')
    services_json=$(printf '%s' "$route_json" | jq -c '
        [(.spec.to // empty), (.spec.alternateBackends // [])[]]
        | map(select((.kind // "Service") == "Service" and (.name // "") != "") | .name)
        | unique')
    local ns
    ns=$(printf '%s' "$route_json" | jq -r '.metadata.namespace // empty')

    if host_ends_with_domain "$host" "$src_domain"; then
        host_bound=true
    fi

    if [[ "$host_bound" == true ]]; then
        if [[ -n "$dst_domain" && -n "$ns" ]]; then
            dest_host="${name}-${ns}.${dst_domain}"
        else
            dest_host=""
        fi
        drop_host=true
    else
        dest_host="$host"
        drop_host=false
    fi

    status="ready"
    reason=""
    action=""
    dns_action=""

    if [[ -n "$cert" ]]; then
        validate_cert_pem "$cert" "$host" "$host_bound" "$dest_host"
    elif [[ -n "$ext_secret" ]]; then
        local secret_type ext_pem
        if [[ "$DST_EXT_CERT_SUPPORTED" != "true" ]]; then
            status="blocked"
            reason="la route usa externalCertificate (secret '${ext_secret}') ma il cluster destinazione non supporta il campo"
            action="Abilita externalCertificate sul destinazione oppure converti la route a certificato inline"
        elif [[ -z "$ext_secret_json" ]]; then
            status="blocked"
            reason="il secret '${ext_secret}' referenziato da externalCertificate non esiste sul cluster sorgente"
            action="Verifica il secret TLS della route sul cluster sorgente"
        else
            secret_type=$(printf '%s' "$ext_secret_json" | jq -r '.type // empty')
            ext_pem=$(printf '%s' "$ext_secret_json" | jq -r '.data["tls.crt"] // empty | @base64d')
            if [[ "$secret_type" != "kubernetes.io/tls" ]]; then
                status="blocked"
                reason="il secret '${ext_secret}' non è di tipo kubernetes.io/tls (tipo: ${secret_type:-vuoto})"
                action="Usa un secret di tipo kubernetes.io/tls per externalCertificate"
            elif [[ -z "$ext_pem" ]]; then
                status="blocked"
                reason="il secret '${ext_secret}' non contiene tls.crt"
                action="Verifica il contenuto del secret TLS"
            else
                validate_cert_pem "$ext_pem" "$host" "$host_bound" "$dest_host"
                if [[ "$status" != "ready" ]]; then
                    reason="secret '${ext_secret}': ${reason}"
                fi
            fi
        fi
    fi

    # Reencrypt: una CA del service-ca è specifica del cluster sorgente.
    if [[ "$termination" == "reencrypt" && -n "$dest_ca" ]] && command -v openssl &>/dev/null; then
        if printf '%s' "$dest_ca" | openssl x509 -noout -subject -issuer 2>/dev/null \
            | grep -q 'openshift-service-serving-signer'; then
            warnings+=("destinationCACertificate è la CA del service-ca del sorgente: sul destinazione il certificato del backend sarà firmato da un'altra CA. Rimuovi destinationCACertificate (il router usa automaticamente il service-ca) oppure sostituiscilo con la CA del destinazione")
        fi
    fi

    if [[ "$status" == "ready" ]]; then
        if [[ "$host_bound" == true ]]; then
            dns_action="L'hostname di default '${host}' non viene copiato. Il cluster destinazione assegnerà un nuovo hostname. Aggiorna i client che usavano il vecchio URL."
        elif [[ -n "$host" ]]; then
            dns_action="Aggiorna il record DNS di '${host}' per puntare al router del cluster destinazione."
        else
            dns_action="Nessun hostname impostato: il cluster destinazione ne genererà uno."
            drop_host=true
        fi
    fi

    jq -n \
        --arg name "$name" \
        --arg host "$host" \
        --arg destHost "$dest_host" \
        --arg service "$svc" \
        --arg status "$status" \
        --arg reason "$reason" \
        --arg action "$action" \
        --arg dnsAction "$dns_action" \
        --argjson hostClusterBound "$host_bound" \
        --argjson dropHost "$drop_host" \
        --argjson hasExternalCert "$([[ -n "$cert" || -n "$ext_secret" ]] && echo true || echo false)" \
        --arg externalSecret "$ext_secret" \
        --argjson services "$services_json" \
        --argjson warnings "$(if [[ ${#warnings[@]} -gt 0 ]]; then printf '%s\n' "${warnings[@]}" | jq -R . | jq -s .; else echo '[]'; fi)" \
        '{
            name: $name,
            host: $host,
            destHost: $destHost,
            service: $service,
            status: $status,
            reason: $reason,
            action: $action,
            dnsAction: $dnsAction,
            hostClusterBound: $hostClusterBound,
            dropHost: $dropHost,
            hasExternalCert: $hasExternalCert,
            externalSecret: $externalSecret,
            services: $services,
            warnings: $warnings
        }'
}

clean_route_json() {
    local route_json="$1" drop_host="$2"
    printf '%s' "$route_json" | jq --argjson dropHost "$drop_host" '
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
            .metadata.annotations["openshift.io/host.generated"],
            .status
        )
        | if $dropHost then del(.spec.host) else . end
        | if (.metadata.annotations // {} | length) == 0 then del(.metadata.annotations) else . end
    '
}

clean_service_json() {
    local svc_json="$1"
    printf '%s' "$svc_json" | jq '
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
            .spec.healthCheckNodePort,
            .spec.ipFamilies,
            .spec.ipFamilyPolicy,
            .status
        )
        | if (.spec.clusterIP // "") != "None" then del(.spec.clusterIP, .spec.clusterIPs) else . end
        | if (.metadata.annotations // {} | length) == 0 then del(.metadata.annotations) else . end
    '
}

clean_tls_secret_json() {
    local secret_json="$1"
    printf '%s' "$secret_json" | jq '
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

# collect_dst_warnings <route_json>
# Avvisi che dipendono dallo stato del cluster destinazione. Stampa un array JSON.
collect_dst_warnings() {
    local route_json="$1"
    local -a w=()
    local issuer cluster_issuer issuer_kind certs_secret labels rc=0

    issuer=$(printf '%s' "$route_json" | jq -r '.metadata.annotations["cert-manager.io/issuer"] // empty')
    issuer_kind=$(printf '%s' "$route_json" | jq -r '.metadata.annotations["cert-manager.io/issuer-kind"] // "Issuer"')
    cluster_issuer=$(printf '%s' "$route_json" | jq -r '.metadata.annotations["cert-manager.io/cluster-issuer"] // empty')
    certs_secret=$(printf '%s' "$route_json" | jq -r '.metadata.annotations["cert-utils-operator.redhat-cop.io/certs-from-secret"] // empty')

    if [[ -n "$issuer" ]]; then
        case "$issuer_kind" in
            Issuer)
                oc --context "$DST_CONTEXT" -n "$NAMESPACE" get issuers.cert-manager.io "$issuer" &>/dev/null \
                    || w+=("cert-manager: Issuer '${issuer}' non trovato sul destinazione: il certificato della route non verrà emesso né rinnovato. Migra l'Issuer (e i suoi secret)")
                ;;
            ClusterIssuer)
                oc --context "$DST_CONTEXT" get clusterissuers.cert-manager.io "$issuer" &>/dev/null \
                    || w+=("cert-manager: ClusterIssuer '${issuer}' non trovato sul destinazione: il certificato della route non verrà emesso né rinnovato")
                ;;
            *)
                w+=("cert-manager: issuer esterno '${issuer}' (kind ${issuer_kind}): verifica che esista sul destinazione")
                ;;
        esac
    fi
    if [[ -n "$cluster_issuer" ]]; then
        oc --context "$DST_CONTEXT" get clusterissuers.cert-manager.io "$cluster_issuer" &>/dev/null \
            || w+=("cert-manager: ClusterIssuer '${cluster_issuer}' non trovato sul destinazione: il certificato della route non verrà emesso né rinnovato")
    fi
    if [[ -n "$certs_secret" ]]; then
        oc --context "$DST_CONTEXT" -n "$NAMESPACE" get secret "$certs_secret" &>/dev/null \
            || w+=("cert-utils-operator: il secret '${certs_secret}' non esiste sul destinazione: il certificato non verrà iniettato. Migralo (migrate-secret.sh) e verifica che l'operator sia installato")
    fi

    labels=$(printf '%s' "$route_json" | jq -c '.metadata.labels // {}')
    route_served_on_dst "$labels" || rc=$?
    if [[ "$rc" -eq 1 ]]; then
        w+=("nessun IngressController del destinazione seleziona questa route (routeSelector/namespaceSelector): la route verrà creata ma non sarà servita. Verifica le label della route o lo sharding dei router")
    fi

    if [[ ${#w[@]} -gt 0 ]]; then
        printf '%s\n' "${w[@]}" | jq -R . | jq -s -c .
    else
        echo '[]'
    fi
}

prepare_route() {
    local name="$1"
    local raw decision

    debug "Esporto route '$name'"
    if ! raw=$(oc --context "$SRC_CONTEXT" -n "$NAMESPACE" get route "$name" -o json 2>/dev/null); then
        echo "Errore: route '$name' non trovata nel namespace '$NAMESPACE' sul cluster sorgente." >&2
        jq -n --arg name "$name" '{name:$name, status:"blocked", reason:"route non trovata sul cluster sorgente", action:"Verifica il nome della route", dnsAction:"", host:"", service:"", hostClusterBound:false, dropHost:false, hasExternalCert:false}'
        return 0
    fi

    if [[ "$(printf '%s' "$raw" | jq -r '.metadata.namespace // empty')" != "$NAMESPACE" ]]; then
        raw=$(printf '%s' "$raw" | jq --arg ns "$NAMESPACE" '.metadata.namespace = $ns')
    fi

    local replace_existing=false
    if oc --context "$DST_CONTEXT" -n "$NAMESPACE" get route "$name" &>/dev/null; then
        if [[ "$SKIP_CONFIRM" == "true" ]]; then
            replace_existing=true
            echo "⚠ La route '$name' esiste già sul destinazione: verrà sostituita."
        elif [[ ! -t 0 ]]; then
            echo "⚠ La route '$name' esiste già sul destinazione e non c'è un terminale per confermare: saltata (usa -y per sostituirla)."
            SKIPPED_NAMES+=("$name")
            jq -n --arg name "$name" '{name:$name, status:"skipped", reason:"route già presente, sostituzione non confermata (manca -y)", action:"", dnsAction:"", host:"", service:"", hostClusterBound:false, dropHost:false, hasExternalCert:false}'
            return 0
        else
            local ans
            read -rp "La route '$name' esiste già sul destinazione. Sostituire? [s/N] " ans || true
            if [[ "$ans" =~ ^[sySY]$ ]]; then
                replace_existing=true
            else
                echo "  Saltata."
                SKIPPED_NAMES+=("$name")
                jq -n --arg name "$name" '{name:$name, status:"skipped", reason:"sostituzione rifiutata dall'\''utente", action:"", dnsAction:"", host:"", service:"", hostClusterBound:false, dropHost:false, hasExternalCert:false}'
                return 0
            fi
        fi
    fi

    local ext_secret ext_secret_json=""
    ext_secret=$(printf '%s' "$raw" | jq -r '.spec.tls.externalCertificate.name // empty')
    if [[ -n "$ext_secret" ]]; then
        debug "Leggo secret '$ext_secret' (externalCertificate) dal sorgente"
        ext_secret_json=$(oc --context "$SRC_CONTEXT" -n "$NAMESPACE" get secret "$ext_secret" -o json 2>/dev/null || true)
    fi

    decision=$(decide_route "$raw" "$SRC_APPS_DOMAIN" "$DST_APPS_DOMAIN" "$ext_secret_json")

    local extra_warnings
    extra_warnings=$(collect_dst_warnings "$raw")
    decision=$(printf '%s' "$decision" | jq --argjson w "$extra_warnings" '.warnings += $w')
    local status drop_host
    status=$(printf '%s' "$decision" | jq -r '.status')
    drop_host=$(printf '%s' "$decision" | jq -r '.dropHost')

    if [[ "$status" == "ready" ]]; then
        local cleaned
        cleaned=$(clean_route_json "$raw" "$drop_host")
        printf '%s' "$decision" | jq --argjson route "$cleaned" --argjson rep "$replace_existing" '. + {route: $route, replaceExisting: $rep}'
    else
        printf '%s' "$decision"
    fi
}

migrate_service_if_needed() {
    local svc_name="$1"
    [[ -n "$svc_name" ]] || return 0

    if oc --context "$DST_CONTEXT" -n "$NAMESPACE" get svc "$svc_name" &>/dev/null; then
        echo "  Service '$svc_name' già presente sul destinazione: non lo ricreo."
        return 0
    fi

    local raw cleaned
    if ! raw=$(oc --context "$SRC_CONTEXT" -n "$NAMESPACE" get svc "$svc_name" -o json 2>/dev/null); then
        echo "Errore: service '$svc_name' non trovato sul cluster sorgente." >&2
        return 1
    fi
    cleaned=$(clean_service_json "$raw")
    debug "Creo service '$svc_name' sul destinazione"
    if ! printf '%s\n' "$cleaned" | oc --context "$DST_CONTEXT" -n "$NAMESPACE" apply -f - >/dev/null; then
        echo "Errore durante la creazione del service '$svc_name'." >&2
        return 1
    fi
    echo "  ✔ Service '$svc_name' creato sul cluster destinazione"
}

migrate_tls_secret_if_needed() {
    local secret_name="$1"
    [[ -n "$secret_name" ]] || return 0

    if oc --context "$DST_CONTEXT" -n "$NAMESPACE" get secret "$secret_name" &>/dev/null; then
        echo "  ⚠ Secret '$secret_name' già presente sul destinazione: non lo sovrascrivo (verifica che il certificato sia corretto)."
        return 0
    fi

    local raw cleaned
    if ! raw=$(oc --context "$SRC_CONTEXT" -n "$NAMESPACE" get secret "$secret_name" -o json 2>/dev/null); then
        echo "Errore: secret '$secret_name' non trovato sul cluster sorgente." >&2
        return 1
    fi
    cleaned=$(clean_tls_secret_json "$raw")
    debug "Creo secret '$secret_name' sul destinazione"
    if ! printf '%s\n' "$cleaned" | oc --context "$DST_CONTEXT" -n "$NAMESPACE" apply -f - >/dev/null; then
        echo "Errore durante la creazione del secret '$secret_name'." >&2
        return 1
    fi
    echo "  ✔ Secret TLS '$secret_name' creato sul cluster destinazione"
}

# Concede al ServiceAccount del router il permesso di leggere solo il secret
# indicato: è richiesto da externalCertificate (l'API server lo verifica con
# una SubjectAccessReview alla creazione della route).
ensure_router_secret_access() {
    local secret_name="$1"
    [[ -n "$secret_name" ]] || return 0

    local rbac_name="router-secret-reader-${secret_name}"
    rbac_name="${rbac_name:0:253}"

    local manifest
    manifest=$(jq -n \
        --arg name "$rbac_name" \
        --arg ns "$NAMESPACE" \
        --arg secret "$secret_name" \
        --arg saNs "$ROUTER_SA_NAMESPACE" \
        --arg sa "$ROUTER_SA_NAME" \
        '{
            apiVersion: "v1",
            kind: "List",
            items: [
                {
                    apiVersion: "rbac.authorization.k8s.io/v1",
                    kind: "Role",
                    metadata: {name: $name, namespace: $ns},
                    rules: [{
                        apiGroups: [""],
                        resources: ["secrets"],
                        resourceNames: [$secret],
                        verbs: ["get", "list", "watch"]
                    }]
                },
                {
                    apiVersion: "rbac.authorization.k8s.io/v1",
                    kind: "RoleBinding",
                    metadata: {name: $name, namespace: $ns},
                    roleRef: {apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: $name},
                    subjects: [{kind: "ServiceAccount", name: $sa, namespace: $saNs}]
                }
            ]
        }')

    debug "Applico Role/RoleBinding '$rbac_name' per il router"
    if ! printf '%s\n' "$manifest" | oc --context "$DST_CONTEXT" -n "$NAMESPACE" apply -f - >/dev/null; then
        echo "Errore durante la creazione di Role/RoleBinding '$rbac_name' per il router." >&2
        return 1
    fi
    echo "  ✔ Role/RoleBinding '$rbac_name': il router può leggere il secret '$secret_name'"
}

apply_route_item() {
    local item="$1"
    local name route_json do_replace ext_secret
    name=$(printf '%s' "$item" | jq -r '.name')
    route_json=$(printf '%s' "$item" | jq -c '.route')
    do_replace=$(printf '%s' "$item" | jq -r '.replaceExisting // false')
    ext_secret=$(printf '%s' "$item" | jq -r '.externalSecret // empty')

    local svc_name
    while IFS= read -r svc_name; do
        [[ -n "$svc_name" ]] || continue
        migrate_service_if_needed "$svc_name" || return 1
    done < <(printf '%s' "$item" | jq -r '(.services // [.service]) | .[]')

    if [[ -n "$ext_secret" ]]; then
        migrate_tls_secret_if_needed "$ext_secret" || return 1
        ensure_router_secret_access "$ext_secret" || return 1
    fi

    if [[ "$do_replace" == "true" ]]; then
        replace_resource route "$name" "$route_json" || return 1
    else
        debug "Creo route '$name' sul destinazione"
        if ! printf '%s\n' "$route_json" | oc --context "$DST_CONTEXT" -n "$NAMESPACE" apply -f - >/dev/null; then
            echo "Errore durante la creazione della route '$name'." >&2
            return 1
        fi
    fi

    if [[ "$do_replace" == "true" ]]; then
        echo "✔ Route '$name' sostituita sul cluster destinazione"
    else
        echo "✔ Route '$name' creata sul cluster destinazione"
    fi
}

print_plan() {
    local item
    echo ""
    echo "Route pronte alla migrazione:"
    if [[ ${#READY_ITEMS[@]} -eq 0 ]]; then
        echo "  (nessuna)"
    else
        for item in "${READY_ITEMS[@]}"; do
            printf '%s' "$item" | jq -r '
                "  - \(.name) host=\(.host // "(vuoto)")" +
                (if .hostClusterBound then " [hostname di default: verrà rimosso]" else "" end) +
                (if (.externalSecret // "") != "" then " [externalCertificate: secret \(.externalSecret) ok]"
                 elif .hasExternalCert then " [certificato esterno ok]" else "" end) +
                "\n      service: \(if ((.services // []) | length) > 0 then (.services | join(", ")) else "(nessuno)" end)" +
                ((.warnings // []) | map("\n      ⚠ " + .) | join(""))
            '
        done
    fi

    echo ""
    echo "Route bloccate:"
    if [[ ${#BLOCKED_ITEMS[@]} -eq 0 ]]; then
        echo "  (nessuna)"
    else
        for item in "${BLOCKED_ITEMS[@]}"; do
            printf '%s' "$item" | jq -r '
                "  - \(.name): \(.reason)\n      → \(.action)"
            '
        done
    fi
}

print_summary() {
    local migrated="$1"
    local item
    echo ""
    echo "============================================================"
    echo "Riepilogo: ${migrated} migrate, ${#BLOCKED_ITEMS[@]} bloccate, ${#SKIPPED_NAMES[@]} saltate, ${#FAILED_NAMES[@]} errori"

    if [[ "$migrated" -gt 0 ]]; then
        echo ""
        echo "Migrate:"
        for item in "${READY_ITEMS[@]}"; do
            local applied
            applied=$(printf '%s' "$item" | jq -r '.applied // false')
            [[ "$applied" == "true" ]] || continue
            printf '%s' "$item" | jq -r '
                "  - \(.name)" +
                (if .hostClusterBound then
                    " (hostname di default: il destinazione assegna un nuovo host)"
                 else
                    " (host personalizzato: \(.host))"
                 end) +
                "\n      → \(.dnsAction)" +
                ((.warnings // []) | map("\n      ⚠ " + .) | join(""))
            '
        done
    fi

    if [[ ${#BLOCKED_ITEMS[@]} -gt 0 ]]; then
        echo ""
        echo "Bloccate:"
        for item in "${BLOCKED_ITEMS[@]}"; do
            printf '%s' "$item" | jq -r '
                "  - \(.name): \(.reason)\n      → \(.action)"
            '
        done
    fi

    if [[ ${#SKIPPED_NAMES[@]} -gt 0 ]]; then
        echo ""
        echo "Saltate:"
        for item in "${SKIPPED_NAMES[@]}"; do
            echo "  - $item"
        done
    fi

    if [[ ${#FAILED_NAMES[@]} -gt 0 ]]; then
        echo ""
        echo "Errori in apply:"
        for item in "${FAILED_NAMES[@]}"; do
            echo "  - $item"
        done
    fi
    echo "============================================================"
}

# ==========================================
# PARSING ARGOMENTI
# ==========================================
while getopts "s:d:n:yvh" opt; do
    case "$opt" in
        s) SRC_CONTEXT="$OPTARG" ;;
        d) DST_CONTEXT="$OPTARG" ;;
        n) NAMESPACE="$OPTARG" ;;
        y) SKIP_CONFIRM=true ;;
        v) DEBUG=true ;;
        h) usage ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))

if [[ $# -eq 0 ]]; then
    echo "Errore: specifica almeno un nome di route." >&2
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
check_dependencies

if [[ -z "$NAMESPACE" ]]; then
    resolve_namespace "$SRC_CONTEXT"
    echo "Namespace non specificato: uso '$NAMESPACE' (progetto corrente di $SRC_CONTEXT)"
fi

echo "============================================================"
echo "Migrazione Route: ${NAMES[*]}"
echo "  Namespace:    $NAMESPACE"
echo "  Sorgente:     $SRC_CONTEXT"
echo "  Destinazione: $DST_CONTEXT"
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

resolve_apps_domain "sorgente" "$SRC_CONTEXT" SRC_APPS_DOMAIN
resolve_apps_domain "destinazione" "$DST_CONTEXT" DST_APPS_DOMAIN

DST_INGRESS_CONTROLLERS_JSON=$(oc --context "$DST_CONTEXT" -n openshift-ingress-operator \
    get ingresscontrollers.operator.openshift.io -o json 2>/dev/null || true)
if [[ -z "$DST_INGRESS_CONTROLLERS_JSON" ]]; then
    debug "IngressController del destinazione non leggibili: controllo dello sharding saltato"
fi
DST_NS_LABELS_JSON=$(oc --context "$DST_CONTEXT" get namespace "$NAMESPACE" -o json 2>/dev/null \
    | jq -c '.metadata.labels // {}' 2>/dev/null || echo '{}')
[[ -n "$DST_NS_LABELS_JSON" ]] || DST_NS_LABELS_JSON='{}'

if oc --context "$DST_CONTEXT" explain route.spec.tls.externalCertificate &>/dev/null; then
    DST_EXT_CERT_SUPPORTED=true
fi
debug "Supporto externalCertificate sul destinazione: $DST_EXT_CERT_SUPPORTED"

echo ""
echo "Validazione route..."
for name in "${NAMES[@]}"; do
    item=$(prepare_route "$name")
    status=$(printf '%s' "$item" | jq -r '.status')
    if [[ "$status" == "ready" ]]; then
        READY_ITEMS+=("$item")
    elif [[ "$status" == "skipped" ]]; then
        true
    else
        BLOCKED_ITEMS+=("$item")
    fi
done

print_plan

if [[ ${#READY_ITEMS[@]} -eq 0 ]]; then
    print_summary 0
    exit 1
fi

echo ""
if [[ "$SKIP_CONFIRM" != "true" ]]; then
    read -rp "Procedere con la migrazione di ${#READY_ITEMS[@]} route? [s/N] " confirm || true
    if [[ ! "$confirm" =~ ^[sySY]$ ]]; then
        echo "Operazione annullata."
        exit 0
    fi
fi

echo ""
ok_count=0
updated_ready=()
for item in "${READY_ITEMS[@]}"; do
    name=$(printf '%s' "$item" | jq -r '.name')
    if apply_route_item "$item"; then
        item=$(printf '%s' "$item" | jq '.applied = true')
        updated_ready+=("$item")
        (( ok_count++ )) || true
    else
        FAILED_NAMES+=("$name")
        updated_ready+=("$item")
    fi
done
READY_ITEMS=("${updated_ready[@]}")

print_summary "$ok_count"

if [[ ${#BLOCKED_ITEMS[@]} -gt 0 || ${#FAILED_NAMES[@]} -gt 0 ]]; then
    exit 1
fi
