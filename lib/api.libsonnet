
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

// Fetches the GeoLite2 country database onto the shared volume.
//
// An init container on the API's own image, into an emptyDir, rather than a
// Job and a claim: the file is ~6 MB and MaxMind serves it in a second or two,
// so fetching it on every pod start costs less than a ReadWriteOnce volume
// would — that would force the deployment to Recreate, and a blip on every
// rollout is not a price worth paying for a country column. The script refuses
// to be the reason the pod does not start: every failure path exits 0 with a
// line in the log, and the API treats a missing file as "country unknown",
// which is what it was before this existed.
local geoip_fetcher(pim, config) =
    container.new("geoip", pim.images.API)
    // Absolute: the image's WORKDIR is /app/src, not /app.
    + container.withCommand(["python", "/app/scripts/fetch_geoip.py"])
    + container.withEnvMap({
        GEOIP_DB_PATH: pim.observability.GEOIP_DB_PATH,
        GEOIP_MAX_AGE_DAYS: std.toString(pim.observability.GEOIP_MAX_AGE_DAYS),
        MAXMIND_LICENSE_KEY: envSource.secretKeyRef.withName(config.secrets.api.maxmind_license)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
    })
    + container.withVolumeMounts([
        volumeMount.new("geoip-vol", "/geoip", false),
    ])
    + hardening.resources("50m", "64Mi", "256Mi")
    + hardening.securityContext.rootNoCaps();

{
    generate_manifest(pim,config): {

        deployment: deploy.new(name="wisefood-api", containers=[
            container.new("api", pim.images.API)
            + container.withEnvMap({
                LOG_FORMAT: pim.observability.LOG_FORMAT,
                ANALYTICS_ENABLED: std.toString(pim.observability.ANALYTICS_ENABLED),
                ANALYTICS_CONSENT_MODE: pim.observability.ANALYTICS_CONSENT_MODE,
                ANALYTICS_RETENTION_DAYS: std.toString(pim.observability.ANALYTICS_RETENTION_DAYS),
                // Shared with the platform services that report activity they
                // observed themselves (a search RecipeWrangler ran, tokens
                // FoodChat spent). Unset closes the internal ingest endpoint
                // rather than opening it — same rule as the member assertion.
                WISEFOOD_RELEASE: pim.observability.WISEFOOD_RELEASE,
                // Read-only view of what the geoip init container fetched.
                // The API opens it once at startup and answers "unknown"
                // for every session when it is not there.
                GEOIP_DB_PATH: pim.observability.GEOIP_DB_PATH,
                // Product mail — "here is your meal plan", share links. Wholly
                // separate from the SMTP Keycloak uses for verification and
                // password resets, which it holds in its own realm config.
                // Unset SMTP_HOST turns the feature off rather than failing at
                // send time, so an environment without a mail server simply
                // does not offer it.
                SMTP_HOST: config.api.SMTP_SERVER,
                SMTP_PORT: std.toString(config.api.SMTP_PORT),
                SMTP_USERNAME: config.api.SMTP_USERNAME,
                SMTP_PASSWORD: envSource.secretKeyRef.withName(config.secrets.api.smtp_pass)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                // 465 is implicit TLS; STARTTLS is for 587. Setting both would
                // wrap TLS in TLS and hang until the timeout.
                SMTP_SSL: std.toString(config.api.SMTP_PORT == "465"),
                SMTP_STARTTLS: std.toString(config.api.SMTP_PORT != "465"),
                SMTP_FROM: config.api.SMTP_USERNAME,
                SMTP_FROM_NAME: "WiseFood",
                // Inactivity reminders. Whether and how they are sent (off /
                // experimental / live, timing, caps) is set at runtime from the
                // console's Platform Operations page; this only lets the daily
                // scheduler run. Experimental mode writes to ADMIN_EMAIL when
                // the console names no test recipients.
                NOTIFICATIONS_ENABLED: "true",
                ADMIN_EMAIL: config.admin.email,
                ANALYTICS_KEEP_FULL_IP: std.toString(pim.observability.ANALYTICS_KEEP_FULL_IP),
                ANALYTICS_INGEST_SECRET: envSource.secretKeyRef.withName(config.secrets.api.analytics_ingest)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                PORT: std.toString(pim.ports.API),
                CONTEXT_PATH: "/rest",
                APP_EXT_DOMAIN: config.dns.SCHEME+'://'+config.dns.ROOT_DOMAIN,
                ELASTIC_HOST: "http://elastic:"+std.toString(pim.ports.ELASTIC),
                ES_DIM: pim.catalog.ES_DIM,
                FOODSCHOLAR_URL: "http://foodscholar:"+std.toString(pim.ports.FOODSCHOLAR),
                LANGFUSE_BASE_URL: pim.langfuse.LANGFUSE_BASE_URL,
                LANGFUSE_PUBLIC_KEY: envSource.secretKeyRef.withName(config.secrets.api.langfuse_public_key)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                LANGFUSE_SECRET_KEY: envSource.secretKeyRef.withName(config.secrets.api.langfuse_secret_key)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                // The signed member assertion shared with foodchat.
                //
                // This gateway is the only party that can answer "does this
                // Keycloak user own this member" — the household tables are
                // here — so it signs that answer into an X-WiseFood-Member
                // header and FoodChat verifies the signature. FoodChat is
                // otherwise internally unauthenticated and believes whatever
                // member_id it is handed.
                //
                // MUST be the same value as in lib/foodchat.libsonnet: a
                // mismatch makes FoodChat reject every request this sends.
                //
                // Required, not optional (24 Dec 2026, audit FC-1 / IN-5): the
                // reference was optional, the Secret was never created, and
                // production ran for weeks with FoodChat believing any
                // member_id from anything in the cluster. A missing Secret
                // now stops the pod from starting, so a rollout stalls on the
                // old pod instead of silently running unprotected. Create it
                // before deploying: docs/security-plan-2026-12.md.
                FOODCHAT_ASSERTION_SECRET: envSource.secretKeyRef.withName(config.secrets.api.foodchat_assertion)+envSource.secretKeyRef.withKey("password"),
                // The same signed assertion for RecipeWrangler and FoodScholar,
                // one key each (lib/recipewrangler.libsonnet,
                // lib/foodscholar.libsonnet hold the other half). Optional
                // until both sides ship: unset here or there, both behave as
                // before.
                RECIPEWRANGLER_ASSERTION_SECRET: envSource.secretKeyRef.withName(config.secrets.api.recipewrangler_assertion)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                FOODSCHOLAR_ASSERTION_SECRET: envSource.secretKeyRef.withName(config.secrets.api.foodscholar_assertion)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                MINIO_ENDPOINT: "http://minio:"+std.toString(pim.ports.MINIOAPI),
                MINIO_BUCKET: pim.api.MINIO_BUCKET,
                MINIO_ROOT: 'root',
                MINIO_ROOT_PASSWORD: envSource.secretKeyRef.withName(config.secrets.minio.minio_root)+envSource.secretKeyRef.withKey("password"),
                MINIO_EXT_URL_CONSOLE: dns.s3_console_domain_scheme(config),
                MINIO_EXT_URL_API: dns.s3_domain_scheme(config),
                KEYCLOAK_URL: "http://keycloak:"+std.toString(pim.ports.KEYCLOAK),
                KEYCLOAK_REALM: pim.keycloak.REALM,
                KEYCLOAK_CLIENT_ID: pim.keycloak.KC_WISEFOOD_PRIVATE_CLIENT_ID,
                KEYCLOAK_CLIENT_SECRET: envSource.secretKeyRef.withName(config.secrets.keycloak.wisefood_api)+envSource.secretKeyRef.withKey("secret"),
                KEYCLOAK_EXT_URL: dns.kc_domain_scheme(config),
                KEYCLOAK_ISSUER_URL: dns.kc_domain_scheme(config)+"/realms/"+pim.keycloak.REALM,
                POSTGRES_HOST: pim.db.POSTGRES_HOST,
                POSTGRES_PORT: std.toString(pim.ports.DB),
                POSTGRES_USER: pim.db.WISEFOOD_USER,
                POSTGRES_DB: pim.db.WISEFOOD_DB,
                POSTGRES_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.system)+envSource.secretKeyRef.withKey("password"),
                CACHE_ENABLED: "true",
                REDIS_HOST: "redis",
                REDIS_PORT: std.toString(pim.ports.REDIS),
                GUEST_ENABLED: std.toString(pim.guest.ENABLED),
                GUEST_TTL_SECONDS: std.toString(pim.guest.TTL_SECONDS),
                GUEST_MAX_ACTIVE: std.toString(pim.guest.MAX_ACTIVE),
                // Production surface (audit GW-14, wisefood-api#4): no
                // interactive API docs or schema (off unless "true"; set
                // explicitly), and CORS limited to the app's own origin. The
                // gateway's built-in default still names dev.wisefood.gr.
                // Builds before #4 ignore both; the ingress blocks /rest/docs,
                // /rest/redoc and /rest/openapi.json for them meanwhile.
                API_DOCS_ENABLED: "false",
                CORS_ORIGINS: dns.root_domain_scheme(config),
                // Recipe image previews (GW-2): #4 serves /images/preview only
                // on a signed link or with a token. The UI build in production
                // still requests unsigned previews; its fix (signing through
                // POST /images/preview/sign) is in progress. Until that UI is
                // live, keep anonymous previews on, or cards fall back to the
                // original image URL (slower, nothing broken). Remove this
                // line once the signing UI is deployed. The preview fetcher's
                // other guards (public addresses only, size and time caps)
                // apply either way.
                IMAGE_PREVIEW_ALLOW_ANONYMOUS: "true",
                // Guest claim (GW-15): #4 marks a claimed guest's email as
                // needing verification (GUEST_CLAIM_REQUIRE_EMAIL_VERIFICATION,
                // default true, left at the default). This depends on
                // Keycloak's realm SMTP working (mail.wisefood.gr, smtp-pass):
                // without it, a claimed guest can never sign in again. If mail
                // breaks, set it to "false" here until it is fixed.
                //
                // Client address (GW-9): the gateway's TRUSTED_PROXY_CIDRS
                // defaults to the private ranges, which covers the ingress
                // controller (hostNetwork on wnode07, 192.168.0.4, reaching
                // pods from 10.244.5.0/24) — and also every other pod, since
                // nothing yet stops a pod in any namespace calling the gateway
                // directly. Narrow it once NetworkPolicies are enforced (IN-4).
            })
            // Disk (ephemeral-storage) request, set 15 Dec 2026: with none, the
            // kubelet ranks this pod first for eviction whenever the node runs
            // short of disk, whoever fills it (wnode04 evicted the API and
            // RecipeWrangler that way). The request sits above what it uses.
            + container.resources.withRequestsMixin({ "ephemeral-storage": "256Mi" })
            // Memory, set 24 Dec 2026: it had no limit at all, and FastAPI
            // reads a whole request body into memory before authentication
            // runs (audit GW-1). Measured 0.26 GiB. The ingress now caps
            // bodies (lib/ingress.libsonnet); this caps the process, so a
            // runaway request costs this pod a restart, not the node.
            + hardening.resources("200m", "512Mi", "2Gi")
            + container.withPorts([
                containerPort.newNamed(pim.ports.API, "api"),
            ])
            // Probes. Without a readiness probe the new pod got traffic while
            // still starting and people saw "We lost contact"; a TCP check
            // fixed that. /api/v1/system/ping is the HTTP equivalent: it
            // answers once the app is routing, touches no dependency, and the
            // request middleware neither records nor rate-limits it (it is in
            // its unrecorded and exempt lists). The path is the one the pod
            // sees: the ingress strips /rest before proxying.
            //
            // Liveness on the same route, lenient: a FoodChat turn can hold
            // a worker for two minutes, so only six missed checks in a row
            // (two minutes) count as wedged.
            + hardening.probes(
                startup=hardening.http("/api/v1/system/ping", pim.ports.API) + hardening.timing(5, 60, 3),
                readiness=hardening.http("/api/v1/system/ping", pim.ports.API) + hardening.timing(5, 3, 3),
                liveness=hardening.http("/api/v1/system/ping", pim.ports.API) + hardening.timing(20, 6, 10),
            )
            // Every FoodChat turn passes through here and can take a minute
            // or two: let the Service drop this pod first, then give those
            // requests time (grace period below). PID 1 is `sh -c uvicorn`,
            // which does not pass SIGTERM on, so in-flight requests run until
            // the grace period ends rather than until they are done.
            + container.lifecycle.preStop.exec.withCommand(["sleep", "5"])
            + container.withVolumeMounts([
                volumeMount.new("geoip-vol", "/geoip", true),
            ])
            // Runs as root (the image sets no user) but needs no capability:
            // see lib/hardening.libsonnet.
            + hardening.securityContext.rootNoCaps(),
        ],
        podLabels={
        'app.kubernetes.io/name': 'api',
        'app.kubernetes.io/component': 'wisefood-api',
        })
        + deploy.spec.template.spec.withTerminationGracePeriodSeconds(210)
        + hardening.noServiceAccountToken(deploy)
        + deploy.spec.template.spec.withInitContainers([
            podinit.wait4_postgresql("wait4-db", pim, config),
            podinit.wait4_http("wait4-elastic", "http://elastic:"+std.toString(pim.ports.ELASTIC)+"/_cluster/health"),
            podinit.wait4_http("wait4-keycloak", "http://keycloak:9000/health/ready"),
            geoip_fetcher(pim, config),
        ])
        + deploy.spec.template.spec.withVolumes([
            vol.fromEmptyDir("geoip-vol") + vol.emptyDir.withSizeLimit("64Mi"),
        ]),

        dc_svc: svcs.serviceFor(self.deployment),

        // Ages activity data out. Runs nightly on the same image as the API,
        // so it shares the connection settings and the schema it is pruning.
        // Feedback is never deleted by it — somebody wrote that on purpose and
        // an expert may not have read it yet.
        analytics_retention: {
            apiVersion: "batch/v1",
            kind: "CronJob",
            metadata: { name: "analytics-retention" },
            spec: {
                schedule: "17 3 * * *",
                concurrencyPolicy: "Forbid",
                successfulJobsHistoryLimit: 3,
                failedJobsHistoryLimit: 3,
                jobTemplate: { spec: {
                    // A prune that cannot finish should stop and be noticed,
                    // not retry against a table it is already struggling with.
                    backoffLimit: 1,
                    activeDeadlineSeconds: 3600,
                    template: { spec: {
                        restartPolicy: "Never",
                        // Kubernetes otherwise injects a Docker-link variable
                        // for every service in the namespace, and `redis` sets
                        // REDIS_PORT to `tcp://10.x.x.x:6379`. The API
                        // deployment overrides that with a real port and never
                        // noticed; this job does not, and died on every run.
                        // The job talks to Postgres by DNS and needs none of
                        // them.
                        enableServiceLinks: false,
                        automountServiceAccountToken: false,
                        containers: [
                            container.new("retention", pim.images.API)
                            // Absolute: the image's WORKDIR is /app/src, not /app.
                            + container.withCommand(["python", "/app/scripts/apply_analytics_retention.py"])
                            // Batched DELETEs; the work happens in Postgres.
                            + hardening.resources("50m", "128Mi", "512Mi")
                            + hardening.securityContext.rootNoCaps()
                            + container.withEnvMap({
                                LOG_FORMAT: pim.observability.LOG_FORMAT,
                                ANALYTICS_RETENTION_DAYS: std.toString(pim.observability.ANALYTICS_RETENTION_DAYS),
                                POSTGRES_HOST: pim.db.POSTGRES_HOST,
                                POSTGRES_PORT: std.toString(pim.ports.DB),
                                POSTGRES_USER: pim.db.WISEFOOD_USER,
                                POSTGRES_DB: pim.db.WISEFOOD_DB,
                                POSTGRES_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.system)+envSource.secretKeyRef.withKey("password"),
                            }),
                        ],
                    } },
                } },
            },
        },
    }

}