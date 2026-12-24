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
local service = k.core.v1.service;
local secret = k.core.v1.secret;
local podinit = import "podinit.libsonnet";
local envSource = k.core.v1.envVarSource;
{
    generate_manifest(pim,config): {

        // 10Gi: expanded live from 5Gi (see lib/elastic.libsonnet).
        neo4j_pvc: pvol.pvcWithDynamicStorage(
            "neo4j-storage", 
            "10Gi", 
            pim.dynamic_volume_storage_class),

        statefulset: stateful.new(name="neo4j", containers=[
            container.new("neo4j", pim.images.NEO4J)
            + hardening.pullPolicy(pim.images.NEO4J)
            + container.withEnvMap({
                NEO4J_AUTH: envSource.secretKeyRef.withName(config.secrets.neo4j.neo4j_auth)+envSource.secretKeyRef.withKey("password"),
                NEO4J_PLUGINS: '["apoc"]',
                NEO4J_server_config_strict__validation_enabled: "false",
                NEO4J_ACCEPT_LICENSE_AGREEMENT: "yes",
                NEO4J_dbms_default__database: "neo4j",
                // Memory, set explicitly 24 Dec 2026. With nothing set Neo4j
                // sizes its heap and page cache from the NODE's 16 GB (heap
                // up to 4 GB, page cache up to ~6 GB) and can grow until the
                // node runs out. Measured 1.1 GiB resident on a 3.5 GB store
                // (FoodScholar's graph plus the dated recipe database). The
                // container limit below covers heap + page cache + ~1 GB of
                // JVM overhead, plus a neo4j-admin process (its own JVM, in
                // this same container) during a data refresh.
                NEO4J_server_memory_heap_initial__size: "1g",
                NEO4J_server_memory_heap_max__size: "2g",
                NEO4J_server_memory_pagecache_size: "2g",
            })
            + hardening.resources("250m", "2Gi", "6Gi")
            + container.withPorts([
                containerPort.newNamed(pim.ports.NEO4J, "neo4j"),
                containerPort.newNamed(pim.ports.NEO4J_BOLT, "bolt"),
            ])
            // Bolt is what RecipeWrangler and FoodScholar connect to, and it
            // opens once the DBMS is up (as in Neo4j's own Helm chart).
            // Startup allows 15 minutes for store recovery. NOTE for data
            // refreshes: stopping the server process inside the pod (rather
            // than one database) now gets the pod restarted after ~2 minutes.
            + hardening.probes(
                startup=hardening.tcp(pim.ports.NEO4J_BOLT) + hardening.timing(10, 90, 5),
                readiness=hardening.tcp(pim.ports.NEO4J_BOLT) + hardening.timing(10, 3, 5),
                liveness=hardening.tcp(pim.ports.NEO4J_BOLT) + hardening.timing(20, 6, 5),
            )
            + hardening.securityContext.rootDropsPriv(hardening.NEO4J_CAPS)
            + container.withVolumeMounts([
                volumeMount.new("neo4j-vol", "/data", false),
            ])
        ],
        podLabels={
        'app.kubernetes.io/name': 'neo4j',
        'app.kubernetes.io/component': 'neo4j',
        })
        + stateful.spec.template.spec.withVolumes([
            vol.fromPersistentVolumeClaim("neo4j-vol", "neo4j-storage")
        ])
        + stateful.spec.template.spec.withInitContainers([
            container.new("neo4j-import", pim.images.NEO4J)
            + hardening.pullPolicy(pim.images.NEO4J)
            + container.withCommand([
                "bash",
                "-c",
                'if [ ! -d "/data/databases/neo4j" ]; then neo4j-admin database load --from-path=/import neo4j --overwrite-destination=true; fi'
                ])
            // Only does work on an empty volume (a 0.7 GB dump load); sized
            // like the server so a first start is not OOM-killed.
            + hardening.resources("250m", "1Gi", "6Gi")
            // Runs neo4j-admin as root on a volume the server's entrypoint
            // has chowned to `neo4j`.
            + hardening.securityContext.rootDropsPriv(hardening.POSTGRES_CAPS)
            + container.withVolumeMounts([
                volumeMount.new("neo4j-vol", "/data", false),
            ])
        ])
        + hardening.noServiceAccountToken(stateful),


        neo4j_svc: svcs.serviceFor(self.statefulset),
    }

}