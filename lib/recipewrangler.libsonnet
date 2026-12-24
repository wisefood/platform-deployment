
local k = import "k.libsonnet";
local hardening = import "hardening.libsonnet";
local pvol = import "pvolumes.libsonnet";
local svcs = import "services.libsonnet";
local PORT = import "stdports.libsonnet";

local deploy = k.apps.v1.deployment;
local container = k.core.v1.container;
local stateful = k.apps.v1.statefulSet;
local containerPort = k.core.v1.containerPort;
local pod = k.core.v1.pod;
local port = k.core.v1.containerPort;
local volumeMount = k.core.v1.volumeMount;
local vol = k.core.v1.volume;
local cmap = k.core.v1.configMap;
local service = k.core.v1.service;
local secret = k.core.v1.secret;
local podinit = import "podinit.libsonnet";
local envSource = k.core.v1.envVarSource;

{
    generate_manifest(pim,config): {

        deployment: deploy.new(name="recipewrangler", containers=[
            container.new("fs", pim.images.RECIPEWRANGLER)
            // Explicit, though :latest already implies it — the db-rw container
            // below says it too, and a pull policy you have to infer from the
            // tag is one more thing to get wrong. Note this still only governs
            // whether a STARTING pod pulls: pushing a new :latest does nothing
            // until the pod is replaced, which is what `tk apply` does here by
            // changing the pod template.
            + container.withImagePullPolicy("Always")
            + container.withEnvMap({
                LOG_FORMAT: pim.observability.LOG_FORMAT,
                ANALYTICS_ENABLED: std.toString(pim.observability.ANALYTICS_ENABLED),
                ANALYTICS_INGEST_URL: pim.observability.ANALYTICS_INGEST_URL,
                // Shared with the gateway. Unset closes the ingest endpoint and
                // leaves this service reporting nothing — off, never open.
                ANALYTICS_INGEST_SECRET: envSource.secretKeyRef.withName(config.secrets.api.analytics_ingest)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                CHROMA_HOST: "chromadb",
                EMBED_MODEL_NAME: "BAAI/bge-small-en-v1.5",
                EMBED_BATCH_SIZE: "256",
		        EMBED_DEVICE: "cpu",
                CHROMA_PORT: std.toString(pim.ports.CHROMA),
                GROQ_API_KEY: envSource.secretKeyRef.withName(config.secrets.api.groq_api_key)+envSource.secretKeyRef.withKey("password"),
                // Models. Every model the app talks to is named here; nothing is
                // left to an in-image default (same rule as foodchat.libsonnet
                // and foodscholar.libsonnet). RecipeWrangler was the one service
                // that did NOT follow that rule, and it is the reason this block
                // exists: when Groq shut down llama-3.3-70b-versatile and
                // llama-3.1-8b-instant on 2026-08-16, its six in-image defaults
                // went dead with nothing here to override them. The parser was
                // the visible casualty — POST /recipes/profile answered 503
                // "Profiling pipeline request failed." on every call, which read
                // as an outage rather than as a dead model id. Naming the ids
                // here is what makes the next retirement a config edit instead
                // of a rebuild.
                //
                // Extraction and parsing — span-picking against a strict schema
                // rather than judgment. gpt-oss-20b is verified against
                // ParsedRecipe's seven required fields; llama-3.1-8b-instant was
                // rejected for this job long ago because it routinely omitted
                // `directions`, so do not put an 8b-class model back here.
                SEARCH_LLM_SOURCE: "groq",
                SEARCH_MAIN_MODEL: "openai/gpt-oss-20b",
                GUARDRAILS_MODEL: "openai/gpt-oss-20b",
                PARSE_LLM: "openai/gpt-oss-20b",
                // The parser's completion budget, and the second reason this
                // endpoint has answered 503.
                //
                // Groq's json_schema mode must emit the WHOLE ParsedRecipe
                // document inside this budget, and gpt-oss-20b is a reasoning
                // model whose thinking is charged against the same allowance.
                // With nothing set the provider applied its own ceiling and a
                // long recipe came back as
                //   400 json_validate_failed: "max completion tokens reached
                //   before generating a valid document"
                // The Groq SDK does not retry a 400 — it retries 408/409/429
                // and 5xx — so the app's max_retries=2 never applied and one
                // overflow was a hard 503. Intermittent by recipe length,
                // which is what made it read as a flake rather than a bug.
                //
                // A cap is not a charge: recipes that finish early are
                // unaffected, so this only ever buys headroom. Raise it if
                // long recipes still fail; the app also retries at double this
                // value before giving up.
                PARSE_LLM_MAX_TOKENS: "8192",
                WEIGHT_LLM: "openai/gpt-oss-20b",
                // The substitution judge, which decides whether a candidate that
                // lowers a recipe's carbon footprint is actually a sensible swap.
                //
                // ADAPT_LLM_SOURCE is the important line: the app defaults it to
                // `vllm` at localhost:8005, and no vLLM is deployed in this
                // cluster. rerank_with_llm returns None on ANY failure and the
                // caller falls back to deterministic ranking, so that default
                // silently disabled the judge instead of failing — which is what
                // produced the Round 2 finding that sustainability substitutions
                // were nutritionally illogical (milk -> condensed milk). Judgment
                // tier, so 120b, matching the other two services.
                ADAPT_LLM_SOURCE: "groq",
                ADAPT_LLM_MODEL: "openai/gpt-oss-120b",
                NEO4J_URI: "bolt://neo4j:7687",
                // The recipe graph lives in its own database on the shared
                // Neo4j (FoodScholar keeps `neo4j`). Each data refresh loads into
                // a new dated database and switches here. The volumes have no
                // room for two copies, so the previous database is dropped
                // during the refresh; its dump in MinIO
                // (dumps/<date>-prod-before-refresh/) is the rollback.
                NEO4J_DATABASE: "recipewrangler-20261211",
                NEO4J_AUTH: envSource.secretKeyRef.withName(config.secrets.neo4j.neo4j_auth)+envSource.secretKeyRef.withKey("password"),
                // Same pattern as the graph: the 2026-12-11 bundle restored into
                // a new database, replacing `nutrients_20261123` (dump in MinIO).
                NUTRITION_DB: "nutrients_20261211",
		        NUTRITION_USER: "postgres",
                RECIPE_CACHE_ENABLED: "true",
                REDIS_URL: "redis://redis:6379",
                REDIS_RECIPE_DB: "7",
                NUTRITION_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.postgres)+envSource.secretKeyRef.withKey("password"),          
                NUTRITION_HOST: "db-rw",
                NUTRITION_PROFILES_TABLE: "nutrients-recipe-profiles",
                ELASTIC_URL: "http://elastic:"+std.toString(pim.ports.ELASTIC),
            })
            // Who is calling. RecipeWrangler does no authentication of its
            // own and believes the identity the gateway forwards; with this
            // set, it accepts that identity only when the gateway's HMAC
            // signature checks out. Same value as RECIPEWRANGLER_ASSERTION_
            // SECRET in lib/api.libsonnet. Optional until both sides ship:
            // unset on either side, both behave as before.
            + container.withEnvMap({
                RECIPEWRANGLER_ASSERTION_SECRET: envSource.secretKeyRef.withName(config.secrets.api.recipewrangler_assertion)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                // No model downloads at runtime. NOT YET: the embedding model
                // (BAAI/bge-small-en-v1.5, EMBED_MODEL_NAME above) has to be
                // baked into the image first, or startup fails offline. The
                // image already sets it for the matching model's own cache.
                // Uncomment once the build includes the embedding model:
                // HF_HUB_OFFLINE: "1",
            })
            // Disk (ephemeral-storage) request, set 15 Dec 2026: with none, the
            // kubelet ranks this pod first for eviction whenever the node runs
            // short of disk, whoever fills it (wnode04 evicted the API and
            // RecipeWrangler that way). The request sits above what it uses.
            + container.resources.withRequestsMixin({ "ephemeral-storage": "1Gi" })
            // Memory, set 24 Dec 2026 (it had none, so it was BestEffort and
            // first in line for eviction). torch, the bge-small embedding
            // model and the matching vocabularies are resident from start;
            // warm-up then fills the search, sustainability and simulate
            // pools. Measured 0.57 GiB 14 minutes after a start and ~1.0 GiB
            // warm (audit, 24 Dec). The limit leaves room for the simulate
            // and adaptation paths, which build large frames per request.
            + hardening.resources("250m", "1536Mi", "4Gi")
            // Probes. On 24 Dec 2026 a rollout killed the old pod one second
            // after the new container started, before anything was warm.
            //
            //   readiness  GET /ready (RecipeWrangler-Backend#26): 503 until
            //              every startup warm-up (service tables, search app,
            //              swap pools, /simulate release records, embedding
            //              model) has finished once; failed warm-ups retry
            //              after 30/120/300 s. During a rollout the old pod
            //              serves until then. Builds older than #26 have no
            //              /ready and would never become ready: deploy that
            //              image and this probe together.
            //   liveness   GET /health: static and async (answers even while
            //              a /profile request is busy), so only a wedged
            //              process is restarted.
            //   startup    GET /health, ten minutes: covers the embedding
            //              model loading before uvicorn serves. It is not on
            //              /ready on purpose: a warm-up that is slow because
            //              db-rw is cold or down would turn into restart
            //              loops, which make it slower still. Readiness
            //              already keeps a cold pod out of rotation.
            + hardening.probes(
                startup=hardening.http("/health", pim.ports.RECIPEWRANGLER) + hardening.timing(10, 60, 5),
                readiness=hardening.http("/ready", pim.ports.RECIPEWRANGLER) + hardening.timing(10, 3, 5),
                liveness=hardening.http("/health", pim.ports.RECIPEWRANGLER) + hardening.timing(20, 6, 5),
            )
            + hardening.securityContext.rootNoCaps()
            + container.withPorts([
                containerPort.newNamed(pim.ports.RECIPEWRANGLER, "fs"),
            ]),
        ],
        podLabels={
        'app.kubernetes.io/name': 'rw',
        'app.kubernetes.io/component': 'recipewrangler',
        })
        + hardening.noServiceAccountToken(deploy),

        fs_svc: svcs.serviceFor(self.deployment),

        pvc_db_storage: pvol.pvcWithDynamicStorage(
            "postgres-rw-storage", 
            "12Gi", 
            pim.dynamic_volume_storage_class),

        postgres_deployment: stateful.new(name="db-rw", containers=[
            container.new("postgres-rw", pim.images.RECIPEWRANGLER_DB)
            + hardening.pullPolicy(pim.images.RECIPEWRANGLER_DB)
            + container.withEnvMap({
                /* We are using /var/lib/postgresql/data as mountpoint, and initdb does not like it,
                so we just use a subdirectory...
                */
                PGDATA: "/var/lib/postgresql/data/pgdata",
                POSTGRES_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.postgres)+envSource.secretKeyRef.withKey("password"),       
            })
            // Expose port 
            + container.withPorts([
                containerPort.newNamed(pim.ports.DB, "psql")      
            ])
            // The nutrient database (7.2 GB on disk). Postgres itself uses
            // ~30 MiB RSS here; the 2.8 GiB working set measured 24 Dec 2026
            // is the OS cache of the hot tables (release_records alone is
            // 1.3 GB of TOAST, 60 s cold vs 16 s warm). That cache is
            // charged to this container, so the limit is what bounds it: 4Gi
            // keeps today's cache and leaves room for pg_restore during a
            // refresh. Lower it and RecipeWrangler gets slower, not broken.
            + hardening.resources("200m", "1Gi", "4Gi")
            // Probes: see lib/db.libsonnet. Startup allows 30 minutes here:
            // crash recovery on a 7 GB database, or a first start that
            // restores the nutrient dump, must not be cut short.
            + hardening.probes(
                startup=hardening.exec(["pg_isready", "-U", "postgres"]) + hardening.timing(10, 180, 5),
                readiness=hardening.exec(["pg_isready", "-U", "postgres", "-h", "127.0.0.1"]) + hardening.timing(10, 3, 5),
                liveness=hardening.exec(["pg_isready", "-U", "postgres"]) + hardening.timing(10, 6, 5),
            )
            + hardening.securityContext.rootDropsPriv(hardening.POSTGRES_CAPS)
            + container.withVolumeMounts([
                volumeMount.new("postgres-rw-storage-vol", "/var/lib/postgresql/data", false)
            ])
        ],
        podLabels={
            'app.kubernetes.io/name': 'rw-db',
            'app.kubernetes.io/component': 'postgres-rw',
        })
        + stateful.spec.template.spec.withVolumes([
            vol.fromPersistentVolumeClaim("postgres-rw-storage-vol", "postgres-rw-storage")
        ])
        + hardening.noServiceAccountToken(stateful),

        postgres_svc: svcs.headlessService.new("db-rw", "postgres-rw", pim.ports.DB)
    }

}
