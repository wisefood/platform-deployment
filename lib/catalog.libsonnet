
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

        deployment: deploy.new(name="data-catalog", containers=[
            container.new("catalog", pim.images.CATALOG)
            + container.withEnvMap({
                LOG_FORMAT: pim.observability.LOG_FORMAT,
                ANALYTICS_ENABLED: std.toString(pim.observability.ANALYTICS_ENABLED),
                ANALYTICS_INGEST_URL: pim.observability.ANALYTICS_INGEST_URL,
                // Shared with the gateway. Unset closes the ingest endpoint and
                // leaves this service reporting nothing — off, never open.
                ANALYTICS_INGEST_SECRET: envSource.secretKeyRef.withName(config.secrets.api.analytics_ingest)+envSource.secretKeyRef.withKey("password")+envSource.secretKeyRef.withOptional(true),
                PORT: std.toString(pim.ports.CATALOG),
                CONTEXT_PATH: "/dc",
                APP_EXT_DOMAIN: dns.root_domain_scheme(config),
                ELASTIC_HOST: "http://elastic:"+std.toString(pim.ports.ELASTIC),
                ES_DIM: pim.catalog.ES_DIM,
                MINIO_ENDPOINT: "http://minio:"+std.toString(pim.ports.MINIOAPI),
                MINIO_BUCKET: pim.catalog.MINIO_BUCKET,
                MINIO_ROOT: 'root',
                MINIO_ROOT_PASSWORD: envSource.secretKeyRef.withName(config.secrets.minio.minio_root)+envSource.secretKeyRef.withKey("password"),
                MINIO_EXT_URL_CONSOLE: dns.s3_console_domain_scheme(config)+'/',
                MINIO_EXT_URL_API: dns.s3_domain_scheme(config)+'/',
                KEYCLOAK_URL: "http://keycloak:"+std.toString(pim.ports.KEYCLOAK),
                KEYCLOAK_EXT_URL: dns.kc_domain_scheme(config),
                KEYCLOAK_ISSUER_URL: dns.kc_domain_scheme(config)+"/realms/"+pim.keycloak.REALM,
                KEYCLOAK_REALM: pim.keycloak.REALM,
                KEYCLOAK_CLIENT_ID: pim.keycloak.KC_WISEFOOD_PRIVATE_CLIENT_ID,
                KEYCLOAK_CLIENT_SECRET: envSource.secretKeyRef.withName(config.secrets.keycloak.wisefood_api)+envSource.secretKeyRef.withKey("secret"),
                CACHE_ENABLED: "true",
                REDIS_HOST: "redis",
                REDIS_PORT: std.toString(pim.ports.REDIS),
            })
            + container.withPorts([
                containerPort.newNamed(pim.ports.CATALOG, "dc"),
            ])
            // Measured 0.44 GiB, 24 Dec 2026 (torch + the MiniLM embedding
            // worker in the same process). The limit is sized for the artifact
            // upload, which reads the whole file into memory before storing
            // it (up to the 1 GB cap) until that path streams.
            + hardening.resources("100m", "1Gi", "3Gi")
            // /api/v1/system/ping is static ("pong"); /system/health touches
            // Elasticsearch, Redis and MinIO and so is no liveness check (a
            // restart does not bring them back). Path as the pod sees it: the
            // ingress strips /dc. Startup allows ten minutes because the
            // embedding model is downloaded from Hugging Face at start.
            + hardening.probes(
                startup=hardening.http("/api/v1/system/ping", pim.ports.CATALOG) + hardening.timing(10, 60, 3),
                readiness=hardening.http("/api/v1/system/ping", pim.ports.CATALOG) + hardening.timing(10, 3, 3),
                liveness=hardening.http("/api/v1/system/ping", pim.ports.CATALOG) + hardening.timing(20, 6, 10),
            )
            + hardening.securityContext.rootNoCaps(),
        ],
        podLabels={
        'app.kubernetes.io/name': 'dc',
        'app.kubernetes.io/component': 'data-catalog',
        })
        + hardening.noServiceAccountToken(deploy)
        // Recreate, not RollingUpdate (wisefood-data-api#1): an old and a new
        // pod must never serve together, because the old code rejects fields
        // the new one writes. A deploy is therefore a short outage of /dc
        // (stop, then start and become ready; the image bakes its embedding
        // model from #2 on). rollingUpdate is set to null explicitly so that
        // `kubectl apply` removes the defaulted rollingUpdate block, which
        // the API refuses next to type Recreate.
        //
        // From wisefood-data-api#2 on, the image runs as uid 10001: add
        // hardening.securityContext.nonRoot(10001) to the container once
        // that image is the one deployed.
        + { spec+: { strategy: { type: "Recreate", rollingUpdate: null } } }
        + deploy.spec.template.spec.withInitContainers([
            podinit.wait4_http("wait4-elastic", "http://elastic:"+std.toString(pim.ports.ELASTIC)+"/_cluster/health"),
            podinit.wait4_http("wait4-keycloak", "http://keycloak:9000/health/ready"),
        ]),

        dc_svc: svcs.serviceFor(self.deployment),
    }

}