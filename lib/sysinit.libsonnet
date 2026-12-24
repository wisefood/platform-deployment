local k = import "k.libsonnet";
local hardening = import "hardening.libsonnet";
local podinit = import "podinit.libsonnet";
local rbac = import "rbac.libsonnet";
local images = import "images.libsonnet";


local deploy = k.apps.v1.deployment;
local job = k.batch.v1.job;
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
local envSource = k.core.v1.envVarSource;
local volumeMount = k.core.v1.volumeMount;
local dns = import "dns.libsonnet";

{
    generate_manifest(pim,config): {

        elasticinitjob: job.new("es-init-job")
            + job.metadata.withLabels({
                'app.kubernetes.io/name': 'es-init',
                'app.kubernetes.io/component': 'esinit',
            })
            + job.spec.template.spec.withContainers(containers=[
                container.new("es-init-container", pim.images.ELASTIC_INIT)
                + hardening.pullPolicy(pim.images.ELASTIC_INIT)
                // Restores the bundled indices into Elasticsearch.
                + hardening.resources("100m", "256Mi", "2Gi")
                + hardening.securityContext.rootNoCaps()
                + container.withEnvMap({
                    ES_URL:"http://elastic:9200"
                })
            ])
            + job.spec.template.spec.withInitContainers([
                podinit.wait4_http("wait4-elastic", "http://elastic:9200/_cluster/health?wait_for_status=yellow&timeout=60s"),
            ])
            // Talks to Elasticsearch only: no Kubernetes API, so no token.
            + job.spec.template.spec.withAutomountServiceAccountToken(false)
            + job.spec.template.spec.withRestartPolicy("Never"),

        dbinitjob: job.new("db-init-job")
            + job.metadata.withLabels({
                'app.kubernetes.io/name': 'db-init',
                'app.kubernetes.io/component': 'dbinit',
            })
            + job.spec.template.spec.withContainers(containers=[
                container.new("db-init-container", pim.images.API)
                + container.withImagePullPolicy("Always")
                + hardening.resources("50m", "128Mi", "512Mi")
                + hardening.securityContext.rootNoCaps()
                + container.withEnvMap({
                    POSTGRES_HOST: pim.db.POSTGRES_HOST,
                    POSTGRES_PORT: std.toString(pim.ports.DB),
                    POSTGRES_USER: pim.db.WISEFOOD_USER,
                    POSTGRES_DB: pim.db.WISEFOOD_DB,
                    POSTGRES_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.system)+envSource.secretKeyRef.withKey("password"),
                    PG_ROOT_USER: pim.db.POSTGRES_USER,
                    PG_ROOT_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.postgres)+envSource.secretKeyRef.withKey("password"),
                    KEYCLOAK_SCHEMA: pim.db.KEYCLOAK_SCHEMA,
                })
                + container.withArgs(args=[
                    "init-db",
                ])  
            ])
            + job.spec.template.spec.withInitContainers([
                podinit.wait4_postgresql("wait4-db", pim, config),
                podinit.wait4_http("wait4-keycloak", "http://keycloak:9000/health/ready"),
            ])
            // Talks to Postgres only: no Kubernetes API, so no token.
            + job.spec.template.spec.withAutomountServiceAccountToken(false)
            + job.spec.template.spec.withRestartPolicy("Never"),
        
        authinitjob: job.new("auth-init-job")
            + job.metadata.withLabels({
                'app.kubernetes.io/name': 'auth-init',
                'app.kubernetes.io/component': 'authinit',
            })
            + job.spec.template.spec.withContainers(containers=[
                container.new("auth-init-container", pim.images.KEYCLOAK_INIT)
                + hardening.pullPolicy(pim.images.KEYCLOAK_INIT)
                + hardening.resources("50m", "128Mi", "512Mi")
                + hardening.securityContext.rootNoCaps()
                + container.withEnvMap({
                    KEYCLOAK_ADMIN : pim.keycloak.KEYCLOAK_ADMIN,
                    KEYCLOAK_ADMIN_PASSWORD : envSource.secretKeyRef.withName(config.secrets.keycloak.sysadmin_pass)+envSource.secretKeyRef.withKey("password"),
                    KEYCLOAK_ADMIN_EMAIL: config.admin.email,
                    KEYCLOAK_REALM: pim.keycloak.REALM,
                    KEYCLOAK_PORT: std.toString(pim.ports.KEYCLOAK),
                    KEYCLOAK_DOMAIN: dns.kc_domain_scheme(config),
                    KUBE_NAMESPACE: pim.namespace,
                    KC_MINIO_CLIENT_ID: pim.keycloak.KC_MINIO_CLIENT_ID,
                    KC_PUBLIC_CLIENT_ID: pim.keycloak.KC_WISEFOOD_PUBLIC_CLIENT_ID,
                    KC_PRIVATE_CLIENT_ID: pim.keycloak.KC_WISEFOOD_PRIVATE_CLIENT_ID,
                    KC_FOODSCHOLAR_CLIENT_ID: pim.keycloak.KC_FOODSCHOLAR_CLIENT_ID,
                    KC_RECIPEWRANGLER_CLIENT_ID: pim.keycloak.KC_RECIPEWRANGLER_CLIENT_ID,
                    KC_FOODCHAT_CLIENT_ID: pim.keycloak.KC_FOODCHAT_CLIENT_ID,

                    MINIO_REDIRECT: dns.s3_console_domain_scheme(config)+"/oauth_callback",
                    PUBLIC_REDIRECT: dns.root_domain_scheme(config)+"/*",

                    // Browser origin of the MinIO console host.
                    MINIO_ORIGIN: dns.s3_console_domain_scheme(config),
                    PUBLIC_ORIGIN: dns.root_domain_scheme(config),

                    MINIO_API_DOMAIN: dns.s3_domain_scheme(config),
                    MINIO_ROOT: 'root',
                    MINIO_ROOT_PASSWORD: envSource.secretKeyRef.withName(config.secrets.minio.minio_root)+envSource.secretKeyRef.withKey("password"),
                    MC_INSECURE: std.toString(config.dns.SCHEME == "http"),

                    SMTP_HOST: config.api.SMTP_SERVER,
                    SMTP_PORT: config.api.SMTP_PORT,
                    SMTP_USER: config.api.SMTP_USERNAME,
                    SMTP_PASSWORD: envSource.secretKeyRef.withName(config.secrets.api.smtp_pass)+envSource.secretKeyRef.withKey("password"),
                })
            ])
            + job.spec.template.spec.withInitContainers([
                podinit.wait4_postgresql("wait4-db", pim, config),
                podinit.wait4_http("wait4-keycloak", "http://keycloak:9000/health/ready"),
            ])
            + job.spec.template.spec.withServiceAccountName("sysinit")
            + job.spec.template.spec.withRestartPolicy("Never"),


        // What the Keycloak bootstrap job (the only user of this account)
        // does with the API: for each confidential client it creates
        // kc-<client>-secret, or, if it exists, replaces it (create, then
        // update on a 409; core-components keycloak-init/run.py). Nothing
        // else: no reads, lists, deletes or ConfigMaps (audit IN-19). Until
        // 24 Dec 2026 it could read and rewrite every Secret in wf-prod.
        //
        // `create` cannot be limited by name (the name is not known when it
        // is authorised), so the job can still add new Secrets; it can no
        // longer read or overwrite any other.
        initrbac: rbac.namespacedRBAC("sysinit", [
            rbac.resourceRule(["create"], [""], ["secrets"]),
            rbac.resourceRule(["update"], [""], ["secrets"])
            + { resourceNames: [
                "kc-" + client + "-secret"
                for client in [
                    pim.keycloak.KC_WISEFOOD_PRIVATE_CLIENT_ID,
                    pim.keycloak.KC_FOODSCHOLAR_CLIENT_ID,
                    pim.keycloak.KC_RECIPEWRANGLER_CLIENT_ID,
                    pim.keycloak.KC_FOODCHAT_CLIENT_ID,
                    pim.keycloak.KC_MINIO_CLIENT_ID,
                ]
            ] },
        ]),
    }
}