# ocp-migration-lab

Script per inventariare e copiare risorse tra due cluster OpenShift, da un bastion con `oc` già configurato.

Gli script di migrazione usano due context kubeconfig:

- `-s` cluster sorgente, oppure `SRC_CONTEXT`
- `-d` cluster destinazione, oppure `DST_CONTEXT`
- namespace; se omesso, è il progetto corrente del context sorgente

Il namespace deve già esistere sul cluster destinazione.

## Requisiti

- `oc` e `jq`
- `skopeo` per `copy-images.sh`
- `openssl` per l'analisi dei certificati sulle route

## Script

| Script | Cosa fa |
|---|---|
| `scripts/scan-namespace.sh` | Report di workload, Secret, ConfigMap, PVC, Service e Route di uno o più namespace |
| `scripts/scan-to-html.sh` | Genera un report HTML interattivo dai JSON prodotti da `scan-namespace.sh` |
| `scripts/copy-images.sh` | Copia immagini tra i registry interni dei due cluster con `skopeo` |
| `scripts/migrate-pvc.sh` | Crea il PVC sul destinazione; con `-C` copia anche i dati. Per le share di rete (NFS/SMB) ricrea il PV statico |
| `scripts/migrate-cm.sh` | Copia una o più ConfigMap |
| `scripts/migrate-secret.sh` | Copia uno o più Secret; quelli gestiti dal cluster si saltano, salvo `-a` |
| `scripts/migrate-route.sh` | Copia Route e i Service referenziati che mancano; con `externalCertificate` anche il Secret TLS e il permesso di lettura per il router |

Ogni script ha l'help con `-h`. Gli script `migrate-*` caricano le funzioni comuni da `scripts/lib/common.sh`: se copi gli script sul bastion, copia anche la directory `lib/`.

## Scan

```bash
./scripts/scan-namespace.sh -s src-cluster my-project
./scripts/scan-namespace.sh -s src-cluster ns-alpha ns-beta ns-gamma
./scripts/scan-namespace.sh -s src-cluster -o report.json my-project
```

I namespace si passano come argomenti posizionali; se omessi, si usa il progetto corrente del context.

Secret, ConfigMap e PVC sono divisi in `[BOUNDED]` e `[UNBOUNDED]`. Per le route con certificato esterno lo scan indica se l'hostname è coperto dal certificato e se hostname o SAN sono legati al dominio del cluster sorgente.

### Rilevamento dipendenze

Durante la scansione di ConfigMap e Secret, lo script analizza i valori delle singole chiavi alla ricerca di pattern che permettano di individuare dipendenze applicative da middleware e servizi esterni. Vengono riconosciuti:

| Tipo | Pattern riconosciuti | Proprietà estratte |
|---|---|---|
| **JDBC** | `jdbc:postgresql://`, `jdbc:mysql://`, Oracle Easy Connect (`@//`, `@tcps://`) e LDAP (`@ldap://`, `@ldaps://`) | host, port, database oppure service, instance, context, username |
| **MongoDB** | `mongodb://`, `mongodb+srv://`, chiave con `mongo*.host` | host, port, database, authDatabase, username |
| **Redis** | `redis://`, `rediss://` | host, port, database |
| **Keycloak** | URL con `/realms/`, hostname contenente `keycloak` o `sso` | host, port, realm, clientId |
| **Kafka** | `bootstrap-servers`, `bootstrap.servers`, chiave con `kafka.*bootstrap` | bootstrapServers, topic, consumerGroup, securityProtocol, saslMechanism, username |
| **AMQP** | `amqp://`, `amqps://` | host, port, username, queue, topic |
| **ActiveMQ** | `failover:(`, `tcp://` con activemq/artemis/61616 | host, port, queue |
| **Servizio interno** | `http(s)://*.svc`, `*.svc.cluster.local` | host, port, path |

L'estrazione avviene in due livelli: (1) parsing dei pattern URL/valore e (2) ricerca di chiavi "sorelle" all'interno della stessa ConfigMap o Secret (es. una chiave `db.username` associata a una chiave `db.url`). Le chiavi sensibili (`password`, `token`, `credential`, `private.key` ecc.) non vengono mai estratte, e nelle URL le credenziali vengono oscurate (`mongodb://user:***@host`, `?password=***`).

Se lo scan non riesce a leggere alcune risorse (per esempio per permessi RBAC insufficienti), lo segnala nel testo, nel JSON (warning `fetchError`) e nell'HTML: il report di quel namespace va considerato incompleto.

> ⚠ I risultati sono euristici e potrebbero non essere completi o attendibili. Rappresentano un aiuto nell'analisi, non un inventario esatto delle dipendenze.

Le dipendenze rilevate compaiono:
- nelle sezioni ConfigMap/Secret del report di ciascun namespace
- nella sezione di riepilogo del namespace (totali, warning, dipendenze aggregate)
- nel report HTML, con badge colorati per tipo e card di dettaglio

### Report strutturato (JSON/YAML)

Con `-o report.json` (o `.yaml`) il report include per ogni namespace una sezione `summary` con:

- **totals** — conteggi di workload, secret, configmap, PVC, service, route
- **unbounded** — numero di secret, configmap e PVC non legati al cluster
- **warnings** — route con hostname o certificato legato al cluster sorgente, mismatch certificato
- **dependencies** — dipendenze aggregate per tipo, con URL, proprietà e sorgente (ConfigMap/Secret)

### Report HTML

A partire dal JSON prodotto dallo scan si può generare un report HTML autocontenuto:

```bash
./scripts/scan-to-html.sh -o report.html report.json
```

Il report offre:
- filtro per namespace e ricerca libera case-insensitive su tutti i nomi degli oggetti
- sezioni collassabili con Expand All / Collapse All
- bottone per copiare in clipboard nomi di risorse, valori e il comando di migrazione di ConfigMap, Secret, PVC e Route
- badge di warning sulle route (hostname/certificato cluster-bound)
- pannello di riepilogo con totali, warning e dipendenze rilevate
- badge colorati per tipo di dipendenza (database, cache, auth, messaging, servizio)
- card di dettaglio per ogni dipendenza con URL e proprietà estratte
- layout ottimizzato per la stampa

Si possono combinare più file JSON in un unico report:

```bash
./scripts/scan-to-html.sh -o combined.html scan-a.json scan-b.json
```

## Migrazione

```bash
./scripts/migrate-cm.sh -s src-cluster -d dst-cluster -n my-project app-config
./scripts/migrate-secret.sh -s src-cluster -d dst-cluster -n my-project db-creds
./scripts/migrate-pvc.sh -s src-cluster -d dst-cluster -n my-project -c thin-csi -C data
./scripts/migrate-route.sh -s src-cluster -d dst-cluster -n my-project web
```

### Sostituzione risorse esistenti

Se una risorsa esiste già sul cluster destinazione, tutti gli script `migrate-*` chiedono conferma prima di sostituirla (cancellazione e ricreazione). Prima di cancellarla, lo script salva la versione esistente: se la ricreazione fallisce, la ripristina (ConfigMap, Secret e Route). Con `-y` la sostituzione è automatica.

Per i PVC la sostituzione cancella il volume e i suoi dati: se la sessione non è interattiva, lo script si ferma a meno che non sia passato esplicitamente `-y`. Anche `migrate-route.sh`, senza terminale e senza `-y`, non sostituisce la route esistente e la segna come saltata.

Esempio:

```bash
./scripts/migrate-cm.sh -s src-cluster -d dst-cluster -y -n my-project app-config
```

### Sostituzione riferimenti al dominio sorgente

`migrate-cm.sh` e `migrate-secret.sh` rilevano i valori che contengono riferimenti al dominio del cluster sorgente (hostname API, dominio apps, dominio base). Prima dell'apply, mostrano i riferimenti trovati e chiedono se sostituirli con i domini del cluster destinazione.

Con `-R` la sostituzione avviene automaticamente senza chiedere:

```bash
./scripts/migrate-cm.sh -s src-cluster -d dst-cluster -R -n my-project app-config
./scripts/migrate-secret.sh -s src-cluster -d dst-cluster -R -y -n my-project db-creds
```

Il mapping viene costruito automaticamente dai domini dei due cluster (es. `apps.ocp4-src.example.com` → `apps.ocp4-dst.example.com`). La sostituzione è letterale. Il dominio base viene ricavato solo dall'hostname API (`api.<base>`) e deve avere almeno tre livelli, così un suffisso generico come `example.com` non viene mai sostituito. I riferimenti che non corrispondono a nessun mapping restano inalterati e vengono segnalati nel riepilogo finale.

### Route

`migrate-route.sh` copia la route così com'è. I problemi già presenti sul sorgente, come un certificato scaduto o che non copre l'hostname, vengono segnalati come avvisi ma non bloccano la migrazione. Lo script blocca solo ciò che la migrazione romperebbe.

- **Hostname di default**: l'hostname generato da OpenShift non viene copiato e il destinazione ne genera uno nuovo. Se la route ha un certificato che copriva il vecchio host ma non copre il nuovo, la route viene bloccata. Una wildcard copre un solo livello (`*.example.com` copre `a.example.com`, non `a.b.example.com`).
- **Service**: vengono migrati, se mancano sul destinazione, sia il Service di `spec.to` sia quelli di `spec.alternateBackends`.
- **`spec.tls.externalCertificate`**: il Secret TLS viene copiato se manca sul destinazione. Vengono creati anche Role e RoleBinding `router-secret-reader-<secret>`, che permettono al router (`openshift-ingress:router`) di leggere solo quel Secret: OpenShift lo richiede per ammettere la route. Se il destinazione non supporta il campo, la route viene bloccata.
- **Avvisi sul destinazione**: lo script segnala:
  - le route reencrypt con `destinationCACertificate` firmato dal service-ca del sorgente;
  - le annotation cert-manager o cert-utils-operator che rimandano a Issuer o Secret assenti sul destinazione;
  - le route che nessun IngressController del destinazione seleziona (sharding). Questo controllo viene saltato se gli IngressController non sono leggibili.

Il dominio apps di ciascun cluster viene letto dalla configurazione ingress, dall'IngressController `default` o da una route con hostname generato nel namespace. Solo come ultima risorsa viene dedotto dall'URL dell'API, con un avviso. Per impostarlo a mano usa `SRC_APPS_DOMAIN` e `DST_APPS_DOMAIN`.

Il riepilogo indica se aggiornare il DNS esterno.

### PVC

Per i PVC, `-c` forza la StorageClass di destinazione e `-m` legge un mapping `sorgente=destinazione`. Lo stesso file si può passare con `SC_MAPPING_FILE`, così il comando non ha bisogno di `-m`. Se la StorageClass non esiste sul destinazione, lo script chiede quale usare.

```bash
export SRC_CONTEXT=src-cluster DST_CONTEXT=dst-cluster SC_MAPPING_FILE=sc-matrix.properties
./scripts/migrate-pvc.sh -n my-project -y data
```

#### PVC su share di rete (NFS / SMB)

Se il PV legato al PVC sorgente punta a una share di rete (`spec.nfs`, oppure un driver CSI in `NETWORK_CSI_DRIVERS`, default `nfs.csi.k8s.io smb.csi.k8s.io`), lo script:

- crea sul destinazione un PV statico con lo stesso nome e la stessa configurazione (server/path, `volumeHandle`, `mountOptions`, secret ref), con `reclaimPolicy: Retain` e pre-legato al PVC tramite `claimRef`;
- applica a PV e PVC la StorageClass risolta (`-c`, `-m` o quella del sorgente);
- migra prima, tramite `migrate-secret.sh`, i secret usati dal PV (es. credenziali SMB) che mancano sul destinazione;
- porta il PV sorgente a `Retain`, così la cancellazione del PVC sorgente non elimina i dati condivisi;
- ignora `-C`, perché i due cluster puntano alla stessa share.

Servono permessi a livello cluster: get/patch `pv` sul sorgente, create/delete `pv` sul destinazione. La raggiungibilità della share dai nodi del destinazione non viene verificata.

## Immagini

I registry si passano senza schema, solo hostname. I token OpenShift si passano con `SRC_TOKEN` e `DST_TOKEN`.

```bash
SRC_TOKEN="$(oc --context src-cluster whoami -t)" \
DST_TOKEN="$(oc --context dst-cluster whoami -t)" \
  ./scripts/copy-images.sh -s "$SRC_REGISTRY" -d "$DST_REGISTRY" my-project/my-app:1.0
```

La verifica TLS dei registry è disattivata per default (cluster con CA interne). Per abilitarla usa `-t` oppure `TLS_VERIFY=true`.
