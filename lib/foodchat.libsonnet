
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
local dns = import "dns.libsonnet";

{
    generate_manifest(pim,config): {

        deployment: deploy.new(name="foodchat", containers=[
            container.new("fc", pim.images.FOODCHAT)
            + container.withEnvMap({
                LOG_FORMAT: pim.observability.LOG_FORMAT,
                ANALYTICS_ENABLED: std.toString(pim.observability.ANALYTICS_ENABLED),
                ANALYTICS_INGEST_URL: pim.observability.ANALYTICS_INGEST_URL,
                // Shared with the gateway. Unset closes the ingest endpoint and
                // leaves this service reporting nothing — off, never open.
                ANALYTICS_INGEST_SECRET: envSource.secretKeyRef.withName(config.secrets.api.analytics_ingest)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                PORT: std.toString(pim.ports.FOODCHAT),
                GROQ_API_KEY: envSource.secretKeyRef.withName(config.secrets.api.groq_api_key)+envSource.secretKeyRef.withKey("password"),
                WISEFOOD_CLIENT_ID: pim.keycloak.KC_FOODCHAT_CLIENT_ID,
                WISEFOOD_CLIENT_SECRET: envSource.secretKeyRef.withName(config.secrets.keycloak.foodchat)+envSource.secretKeyRef.withKey("secret"),
                WISEFOOD_API_URL: dns.core_api_url_scheme(config),
                RECIPEWRANGLER_API_URL: "http://recipewrangler:8001",
                // FoodScholar bridge (M1): nutrition-science answers in chat
                FOODSCHOLAR_API_URL: "http://foodscholar:8001",
                // Session store: dedicated 'foodchat' database on the platform Postgres.
                // The app only reads DATABASE_URL, but the DB password lives in a k8s
                // Secret and cannot be inlined here. We therefore rely on Kubernetes
                // dependent env var expansion: withEnvMap renders env entries in
                // alphabetical key order, so DATABASE_PASSWORD precedes DATABASE_URL
                // in the env list and the kubelet substitutes $(DATABASE_PASSWORD)
                // at container start. Do not rename these vars without preserving
                // that ordering.
                DATABASE_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.system)+envSource.secretKeyRef.withKey("password"),
                DATABASE_URL: "postgresql://"+pim.db.WISEFOOD_USER+":$(DATABASE_PASSWORD)@"+pim.db.POSTGRES_HOST+":"+std.toString(pim.ports.DB)+"/"+pim.db.FOODCHAT_DB,
                // Langfuse: OFF for now (24 Dec 2026, audit FC-6). The address
                // in pim.langfuse (langfuse-web.langfuse.svc.cluster.local) does
                // not resolve on k8s-w: there is no langfuse namespace any more,
                // and langfuse.wisefood.gr resolves but does not answer. Every
                // prompt fetch waited on that dead host.
                //
                // The two keys go too, not only the address: FoodChat traces
                // whenever both keys are set, and with no address the Langfuse
                // SDK defaults to Langfuse Cloud, which would send full prompts
                // (members' health context) to a third party. Without the keys,
                // tracing is off and FoodChat uses its in-code prompts.
                //
                // To turn it back on, deploy Langfuse where the cluster can
                // reach it, then restore all three:
                // LANGFUSE_PUBLIC_KEY: envSource.secretKeyRef.withName(config.secrets.api.langfuse_public_key)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                // LANGFUSE_SECRET_KEY: envSource.secretKeyRef.withName(config.secrets.api.langfuse_secret_key)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                // LANGFUSE_BASE_URL: pim.langfuse.LANGFUSE_BASE_URL,
                // Models. Every model the app talks to is named here; nothing is
                // hardcoded in the image (same rule as foodscholar.libsonnet).
                // Groq shut down llama-3.3-70b-versatile and llama-3.1-8b-instant
                // on 2026-08-16 and BOTH were FoodChat's in-image defaults, so
                // this block is what actually moves it off them.
                //
                // Resolution in the app is narrowest-wins:
                //   FOODCHAT_FAST_MODEL  -> the five structured-output extractors
                //   FOODCHAT_LLM_MODEL   -> every other agent (unset = inherit below)
                //   GROQ_DEFAULT_MODEL   -> fleet default
                // Set the narrowest level you actually mean; a level left unset
                // inherits the next one down. Do not set FOODCHAT_LLM_MODEL to the
                // same value as GROQ_DEFAULT_MODEL — that only hides which one wins.
                //
                // The reasoning tier: batch plan grader, intent orchestrator,
                // diversity/guideline judges, query reconciler, prose writers.
                // Same id foodscholar runs for the equivalent job, deliberately:
                // one reasoning family across the platform is one set of quirks
                // to handle, and the gpt-oss pair is the one already exercised
                // here in production. qwen/qwen3.6-27b is the cheaper fallback if
                // cost becomes the binding constraint — uncomment below.
                GROQ_DEFAULT_MODEL: "openai/gpt-oss-120b",
                // FOODCHAT_LLM_MODEL: "qwen/qwen3.6-27b",
                // Dietary tags, plan spec, seed dishes, preferences and edit
                // commands: span-picking rather than judgment, and several of them
                // run per planning turn.
                FOODCHAT_FAST_MODEL: "openai/gpt-oss-20b",
                GROQ_DEFAULT_TEMPERATURE: "0.0",
                // Reasoning families charge hidden reasoning against the same
                // completion budget as the payload; this clears the 2048 floor
                // foodscholar measured for gpt-oss/qwen3 with room for the batch
                // grader, whose response scales with FOODCHAT_MAX_PLANS_TO_SCORE.
                GROQ_DEFAULT_MAX_TOKENS: "4096",
                // CRITICAL|ERROR|WARNING|INFO|DEBUG; anything else falls back to
                // The data catalog, for dietary guidelines.
                //
                // Unset, FoodChat grades every plan against three hardcoded
                // rules — real guidance, and identical for a member in Ireland,
                // Slovenia, Hungary or Greece. Set, it reads the member's own:
                // the catalog holds ~2,700 rules faceted by region, life stage
                // and health condition.
                //
                // The gateway does NOT proxy the catalog's guideline routes, so
                // this is a direct in-cluster call authenticated with the same
                // Keycloak client pair FoodChat already uses for profiles.
                // Unreachable or slow degrades to the hardcoded three; it never
                // fails a plan.
                DATA_API_URL: "http://data-catalog:"+std.toString(pim.ports.CATALOG),
                // The signed member assertion shared with wisefood-api.
                //
                // FoodChat takes `member_id` as DATA and believes it; only the
                // gateway can answer "does this Keycloak user own this member",
                // because the household tables live there. So the gateway signs
                // that answer and FoodChat verifies the signature — without
                // which anything that can reach this pod's port can act as any
                // member alive.
                //
                // Setting this IS the enable step: there is no separate flag,
                // because a security control with its own feature flag ships
                // disabled and stays that way. It MUST be the same value in
                // lib/api.libsonnet — a mismatch rejects every request.
                //
                // Required (24 Dec 2026, audit FC-1): it used to be optional,
                // the Secret was never created, and production accepted any
                // member_id for weeks. Without the Secret the pod now does not
                // start. Order: create the Secret, restart the gateway (it
                // starts signing, which an unchecking FoodChat ignores), then
                // roll FoodChat.
                FOODCHAT_ASSERTION_SECRET: envSource.secretKeyRef.withName(config.secrets.api.foodchat_assertion)+envSource.secretKeyRef.withKey("password"),
                // INFO rather than failing the boot. The image defaults to INFO,
                // so this exists to raise verbosity without a rebuild.
                LOG_LEVEL: "INFO",
            })
            + container.withPorts([
                containerPort.newNamed(pim.ports.FOODCHAT, "fc"),
            ])
            // Liveness: is the process answering at all.
            //
            // Points at /health, which is deliberately shallow — a liveness
            // probe wired to a dependency check restarts a pod that is working
            // fine, and restarting it does not bring the dependency back. The
            // generous failureThreshold is because a planning turn can occupy a
            // worker for a while; three missed checks in a row means wedged,
            // one means busy.
            + container.livenessProbe.httpGet.withPath("/foodchat/health")
            + container.livenessProbe.httpGet.withPort(pim.ports.FOODCHAT)
            + container.livenessProbe.withInitialDelaySeconds(20)
            + container.livenessProbe.withPeriodSeconds(15)
            + container.livenessProbe.withTimeoutSeconds(5)
            + container.livenessProbe.withFailureThreshold(3)
            // Readiness: can it actually serve.
            //
            // /ready checks the database and the orchestrator — the two things
            // without which every session route 500s — and merely REPORTS the
            // optional dependencies, so a RecipeWrangler blip does not pull the
            // whole chat out of the load balancer. Boot runs migrations and
            // builds four services, hence the initial delay.
            //
            // From foodchat#3 on it also fails while member_assertions is
            // "missing" (no FOODCHAT_ASSERTION_SECRET): a build deployed
            // without the Secret never takes traffic and the rollout stalls
            // on the old pod, by design. Create the Secret first.
            + container.readinessProbe.httpGet.withPath("/foodchat/ready")
            + container.readinessProbe.httpGet.withPort(pim.ports.FOODCHAT)
            + container.readinessProbe.withInitialDelaySeconds(10)
            + container.readinessProbe.withPeriodSeconds(10)
            + container.readinessProbe.withTimeoutSeconds(5)
            + container.readinessProbe.withFailureThreshold(3)
            // A restart must not cut off a plan being made: a planning turn
            // runs for one to two minutes. The pause lets the Service drop
            // this pod before uvicorn stops accepting; uvicorn then finishes
            // the requests it has, within the grace period set below.
            + container.lifecycle.preStop.exec.withCommand(["sleep", "5"])
            // Requests are what the scheduler packs against; limits are the
            // ceiling. Memory is the binding one — the process holds a session
            // cache and a pool of model clients — and CPU is deliberately
            // burstable, because a planning turn is mostly waiting on Groq and
            // RecipeWrangler rather than computing.
            + container.resources.withRequests({ cpu: "100m", memory: "512Mi", "ephemeral-storage": "256Mi" })  // disk: see api.libsonnet
            + container.resources.withLimits({ memory: "1Gi" })
            // The image runs as the non-root user `foodchat`. runAsNonRoot is
            // not set because that user is a name, not a number, and the
            // kubelet refuses to start a container it cannot verify.
            + hardening.securityContext.rootNoCaps(),
        ],
        podLabels={
        'app.kubernetes.io/name': 'fc',
        'app.kubernetes.io/component': 'foodchat',
        })
        + hardening.noServiceAccountToken(deploy)
        + deploy.spec.template.spec.withInitContainers([
            podinit.wait4_postgresql("wait4-db", pim, config),
        ])
        // The 30 s default killed every plan still being made on each deploy.
        + deploy.spec.template.spec.withTerminationGracePeriodSeconds(210),

        fc_svc: svcs.serviceFor(self.deployment),
    }

}