/*
    Deployment of the WiseFood core database component as statefulset
 */
local k = import "k.libsonnet";
local hardening = import "hardening.libsonnet";
local podinit = import "podinit.libsonnet";
local pvol = import "pvolumes.libsonnet";
local svcs = import "services.libsonnet";

local deploy = k.apps.v1.deployment;
local stateful = k.apps.v1.statefulSet;
local container = k.core.v1.container;
local containerPort = k.core.v1.containerPort;
local servicePort = k.core.v1.servicePort;
local volumeMount = k.core.v1.volumeMount;
local pod = k.core.v1.pod;
local vol = k.core.v1.volume;
local service = k.core.v1.service;
local cm = k.core.v1.configMap;
local envVar = k.core.v1.envVar;
local envSource = k.core.v1.envVarSource;


local DB_CONFIG(pim) = {

    ########################################
    ##  DEFAULT DATABASE & SERVER ##########
    ########################################  
    POSTGRES_USER: pim.db.POSTGRES_USER,
    POSTGRES_DB: pim.db.POSTGRES_DEFAULT_DB, 
    POSTGRES_HOST: pim.db.POSTGRES_HOST,
    POSTGRES_PORT: std.toString(pim.ports.DB),

    ########################################
    ##  KEYCLOAK SCHEMA AND USER ###########
    ########################################  
    KEYCLOAK_DB: pim.db.WISEFOOD_DB, 
    KEYCLOAK_USER: pim.db.KEYCLOAK_USER,
    KEYCLOAK_SCHEMA: pim.db.KEYCLOAK_SCHEMA, 

    ########################################
    ##  WISEFOOD SCHEMA AND USER ###########
    ########################################
    WISEFOOD_DB: pim.db.WISEFOOD_DB,
    WISEFOOD_USER: pim.db.WISEFOOD_USER,
    WISEFOOD_SCHEMA: pim.db.WISEFOOD_SCHEMA,

    ########################################
    ##  FOODCHAT SESSION STORE DB ##########
    ########################################
    FOODCHAT_DB: pim.db.FOODCHAT_DB,
};


{

    generate_manifest(pim, config): {

        pvc_db_storage: pvol.pvcWithDynamicStorage(
            "postgres-storage", 
            "5Gi", 
            pim.dynamic_volume_storage_class),

        postgres_deployment: stateful.new(name="db", containers=[
            container.new("postgres", pim.images.POSTGRES)
            + hardening.pullPolicy(pim.images.POSTGRES)
            + container.withEnvMap(DB_CONFIG(pim))
            + container.withEnvMap({
                /* We are using /var/lib/postgresql/data as mountpoint, and initdb does not like it,
                so we just use a subdirectory...
                */
                PGDATA: "/var/lib/postgresql/data/pgdata",
            })
            // Pass secrets to the container by referencing their names
            + container.withEnvMap({   
                POSTGRES_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.postgres)+envSource.secretKeyRef.withKey("password"),          
                KEYCLOAK_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.keycloak)+envSource.secretKeyRef.withKey("password"),
                WISEFOOD_PASSWORD: envSource.secretKeyRef.withName(config.secrets.db.system)+envSource.secretKeyRef.withKey("password"),
            })
            // Expose port 
            + container.withPorts([
                containerPort.newNamed(pim.ports.DB, "psql")      
            ])
            // Keycloak's tables, the platform schema (households, plans,
            // consents, analytics) and FoodChat's sessions. Measured 24 Dec
            // 2026: 76 MiB working set on a 0.2 GB database. Postgres needs
            // little beyond shared_buffers (128 MB default); the limit leaves
            // room for dumps, VACUUM and the analytics retention job, and for
            // the OS cache the database reads through.
            + hardening.resources("100m", "512Mi", "2Gi")

            // Probes.
            //   startup/liveness: pg_isready on the local socket, which the
            //     server answers through crash recovery and first-time init.
            //     Startup gives recovery ten minutes; before it existed, the
            //     liveness check alone killed a server still replaying WAL
            //     after 60 s. Liveness then allows a minute of silence.
            //   readiness: over TCP, which is how every client connects. The
            //     Service is headless, so its DNS name only resolves while
            //     the pod is ready.
            + hardening.probes(
                startup=hardening.exec(["pg_isready", "-U", "postgres"]) + hardening.timing(10, 60, 5),
                readiness=hardening.exec(["pg_isready", "-U", "postgres", "-h", "127.0.0.1"]) + hardening.timing(10, 3, 5),
                liveness=hardening.exec(["pg_isready", "-U", "postgres"]) + hardening.timing(10, 6, 5),
            )
            + hardening.securityContext.rootDropsPriv(hardening.POSTGRES_CAPS)

            + container.withVolumeMounts([
                volumeMount.new("postgres-storage-vol", "/var/lib/postgresql/data", false)
            ])
        ],
        podLabels={
            'app.kubernetes.io/name': 'system-db',
            'app.kubernetes.io/component': 'postgres',
        })
        + stateful.spec.template.spec.withVolumes([
            vol.fromPersistentVolumeClaim("postgres-storage-vol", "postgres-storage")
        ])
        + hardening.noServiceAccountToken(stateful),

        postgres_svc: svcs.headlessService.new("db", "postgres", pim.ports.DB)

    }

}