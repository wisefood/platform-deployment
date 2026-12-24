
local k = import "k.libsonnet";
local hardening = import "hardening.libsonnet";
local pvol = import "pvolumes.libsonnet";
local svcs = import "services.libsonnet";

local container = k.core.v1.container;
local stateful = k.apps.v1.statefulSet;
local containerPort = k.core.v1.containerPort;
local volumeMount = k.core.v1.volumeMount;
local vol = k.core.v1.volume;
local cmap = k.core.v1.configMap;
local envSource = k.core.v1.envVarSource;
local dns = import "dns.libsonnet";

{
    generate_manifest(pim, config):  {
        // 15Gi: expanded live from 12Gi (see lib/elastic.libsonnet).
        pvc_minio_storage: pvol.pvcWithDynamicStorage(
            "minio-storage",
            "15Gi",
            pim.dynamic_volume_storage_class,),

        minio_deployment: stateful.new(name="minio", containers=[
            container.new("minio",pim.images.MINIO)
           + hardening.pullPolicy(pim.images.MINIO)
           + container.withEnvMap({
                MINIO_ROOT_PASSWORD: envSource.secretKeyRef.withName(config.secrets.minio.minio_root)+envSource.secretKeyRef.withKey("password"),
                MINIO_ROOT_USER : 'root',
                // The console is served at the root of its own host; the
                // s3_domain host serves the S3 API only.
                MINIO_BROWSER_REDIRECT_URL: dns.s3_console_domain_scheme(config),
                MINIO_IDENTITY_OPENID_REDIRECT_URI: dns.s3_console_domain_scheme(config)+'/oauth_callback',
           })
           + container.withPorts([
                containerPort.newNamed(pim.ports.MINIO, "minio"),
                containerPort.newNamed(pim.ports.MINIOAPI, "minapi")
           ])
           + container.withCommand(['minio','server','/data','--console-address',':'+pim.ports.MINIO])
           // Measured 0.48 GiB working set, 24 Dec 2026. Multipart uploads
           // (the S3 ingress takes up to 5 GB objects) buffer parts in
           // memory, hence the headroom.
           + hardening.resources("100m", "512Mi", "2Gi")
           // MinIO's own unauthenticated health endpoints on the S3 port.
           + hardening.probes(
                startup=hardening.http("/minio/health/live", pim.ports.MINIOAPI) + hardening.timing(10, 30, 5),
                readiness=hardening.http("/minio/health/ready", pim.ports.MINIOAPI) + hardening.timing(10, 3, 5),
                liveness=hardening.http("/minio/health/live", pim.ports.MINIOAPI) + hardening.timing(20, 6, 5),
           )
           + hardening.securityContext.rootDropsPriv(hardening.MINIO_CAPS)
           + container.withVolumeMounts([
                volumeMount.new("minio-storage-vol","/data",false)
           ])
        ],
        podLabels={
            'app.kubernetes.io/name': 'object-storage',
            'app.kubernetes.io/component': 'minio',
        })
        + stateful.spec.template.spec.withVolumes([
            vol.fromPersistentVolumeClaim("minio-storage-vol","minio-storage")
        ])
        + hardening.noServiceAccountToken(stateful),

        minio_svc: svcs.serviceFor(self.minio_deployment),
    }
}