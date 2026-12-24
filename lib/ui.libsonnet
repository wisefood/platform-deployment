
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

        deployment: deploy.new(name="wisefood-ui", containers=[
            container.new("ui", pim.images.UI)
            // Disk (ephemeral-storage) request, set 15 Dec 2026: with none, the
            // kubelet ranks this pod first for eviction whenever the node runs
            // short of disk, whoever fills it (wnode04 evicted the API and
            // RecipeWrangler that way). The request sits above what it uses.
            + container.resources.withRequestsMixin({ "ephemeral-storage": "64Mi" })
            // nginx serving the built app: 13 MiB measured, 24 Dec 2026.
            + hardening.resources("25m", "64Mi", "256Mi")
            // nginx answers /app/ with the SPA shell as soon as it starts.
            + hardening.probes(
                readiness=hardening.http("/app/", pim.ports.UI) + hardening.timing(10, 3, 3),
                liveness=hardening.http("/app/", pim.ports.UI) + hardening.timing(20, 3, 5),
            )
            // nginx: root master, workers as `nginx`.
            + hardening.securityContext.rootDropsPriv(hardening.NGINX_CAPS)
            + container.withPorts([
                containerPort.newNamed(pim.ports.UI, "ui"),
            ])
            + container.withEnvMap({
                VITE_KEYCLOAK_URL: dns.kc_domain_scheme(config),
                VITE_KEYCLOAK_REALM: pim.keycloak.REALM,
                VITE_KEYCLOAK_CLIENT_ID: "wisefood-ui",
                VITE_WISEFOOD_API_URL: dns.api_url_scheme(config),
                NUXT_PUBLIC_RELEASE: pim.observability.WISEFOOD_RELEASE,
                NUXT_PUBLIC_SENTRY_DSN: "https://62d87e6d48e1a80baeb888582f09a2ec@o4511264744472576.ingest.de.sentry.io/4511264746307665",
                SENTRY_ENABLED: "true",
                CONTEXT_PATH: "/app",
                KG_ENABLED: "true",
                VITE_FLOWS_ORG_ID: pim.flows.ORG_ID,
                VITE_FLOWS_ENVIRONMENT: pim.flows.ENVIRONMENT,
                VITE_FLOWS_API_URL: pim.flows.API_URL,
                // Help panel clips and their manifest: a public-read bucket,
                // so clips are replaced with `mc cp` and no rebuild.
                HELP_MEDIA_BASE_URL: dns.s3_domain_scheme(config) + "/help-media",
                SESSION_SECRET: envSource.secretKeyRef.withName(config.secrets.api.session_secret)+envSource.secretKeyRef.withKey("password"),
            })
        ],
        podLabels={
        'app.kubernetes.io/name': 'ui',
        'app.kubernetes.io/component': 'wisefood-ui',
        })
        + hardening.noServiceAccountToken(deploy),

        ui_svc: svcs.serviceFor(self.deployment),
    }

}