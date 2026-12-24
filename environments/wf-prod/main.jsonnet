
local tk_env = import 'spec.json';
local urllib = import "urllib.libsonnet";
local g = import 'generate.libsonnet';
local defaults = import 'pim.libsonnet';
local secrets = import 'secrets.libsonnet';

{
    _tk_env:: tk_env.spec,
    _config+:: {
        namespace: tk_env.spec.namespace,
        dynamicStorageClass: 'longhorn',
    },
    provisioning:: {
        namespace: $._config.namespace,
        dynamic_volume_storage_class: 'longhorn',
    },
    system:: {
        dns: {
            /*
            In order for the system to be able to operate,
            (2) subdomains (belonging to ROOT_DOMAIN) are needed:
            - KEYCLOAK: Keycloak SSO server needs a dedicated
                        domain in order to serve SSO to services.
                        We choose here to use subdomain which
                        will work just fine.
            - MINIO_API: In order to avoid conflicts with MinIO
                        paths (confusing a MinIO path for a
                        reverse proxy path) we choose to use
                        separate subdomain for the MinIO API only
                        (Note: MinIO CONSOLE is served by a
                        dedicated host, hard-coded in
                        lib/dns.libsonnet as s3.wisefood.gr. )
            */
            SCHEME: "https",
            ROOT_DOMAIN: "demo.wisefood-project.eu",
            KEYCLOAK_SUBDOMAIN: "auth",
            MINIO_SUBDOMAIN: "s3",
        },
        admin: {
            email: "dpetrou@athenarc.gr",
        },
    },
    configuration::
        self.system
        + {
            api: {
                SMTP_SERVER: "mail.wisefood.gr",
                SMTP_PORT: "465",
                SMTP_USERNAME: "admin@wisefood.gr",
            }
        }
        + {
        secrets: {
            db: {
                postgres: "postgres-db-pass",
                system: "wisefood-db-pass",
                keycloak: "keycloak-db-pass",
            },
            keycloak: {
                sysadmin_pass: "sysadmin-pass",
                wisefood_api: "kc-wisefood-api-secret",
                minio: "kc-minio-secret",
                foodscholar: "kc-foodscholar-secret",
                recipewrangler: "kc-recipewrangler-secret",
                foodchat: "kc-foodchat-secret",
            },
            api: {
                smtp_pass: "smtp-pass",
                session_secret: "session-secret",
                groq_api_key: "groq-api-key",
                openai_key: "openai-key",
                langfuse_public_key: "langfuse-public-key",
                langfuse_secret_key: "langfuse-secret-key",
                // Shared HMAC key: the gateway signs the member it authorized,
                // FoodChat verifies the signature. Both read the same secret,
                // and a mismatch rejects every FoodChat request.
                foodchat_assertion: "foodchat-assertion-secret",
                // The same arrangement for RecipeWrangler and FoodScholar: the
                // gateway signs who the caller is, each backend verifies.
                // Optional for now (unset on either side behaves as before);
                // FoodChat's is required. Values are generated at deploy time
                // and never stored here: docs/security-plan-2026-12.md.
                recipewrangler_assertion: "recipewrangler-assertion-secret",
                foodscholar_assertion: "foodscholar-assertion-secret",
                analytics_ingest: "analytics-ingest-secret",
                // MaxMind GeoLite2 licence, for country geolocation of browser
                // sessions. Optional: without it the API starts and the country
                // column stays NULL.
                maxmind_license: "maxmind-license-key"
            },
            minio: {
                minio_root: "sysadmin-pass",
            },
            neo4j: {
                neo4j_auth: "neo4j-auth",
            },
            mongo: {
                mongo_root: "mongo-pass",
            },
        }
        },
    ##########################################
    ## The Platform Independent Model ########
    ##########################################
    pim::
        self.provisioning
        + {
            images: {
                POSTGRES:"wisefood/postgres:latest",
                API: "wisefood/wisefood-api:latest",
                MINIO:"stelareu/minio:latest",
                KEYCLOAK:"wisefood/keycloak:latest",
                KEYCLOAK_INIT:"wisefood/keycloak-init:latest",
                REDIS:"redis:7",
                CATALOG: "wisefood/data-catalog:latest",
                ELASTIC: "docker.elastic.co/elasticsearch/elasticsearch:8.14.3",
                ELASTIC_INIT: "wisefood/elastic-init:latest",
                UI: "wisefood/wisefood-ui:latest",
                FOODSCHOLAR: "wisefood/foodscholar:latest",
                RECIPEWRANGLER: "wisefood/recipe-wrangler:latest",
                RECIPEWRANGLER_DB: "wisefood/postgres-rw:patch",
                FOODCHAT: "wisefood/foodchat:latest",
                NEO4J: "wisefood/neo4j:latest",
            },
        }
        // The data stores and the bootstrap images, pinned by digest (24 Dec
        // 2026, audit IN-11 / IN-19). Each digest is the build running in
        // wf-prod that day (pod status imageID), or for the init jobs the build
        // their last run used; the tag it came from is in the comment. With
        // :latest and imagePullPolicy Always, any restart of a database pulled
        // whatever the tag pointed at by then — for MinIO, a tag another
        // project's account controls. A digest cannot move, and a digest-
        // pinned container is pulled only if the node does not have it.
        //
        // Kept apart from the block above on purpose: the application images
        // there are pinned to release tags by their own change, and a bump of
        // one of those should not have to touch these.
        + {
            images+: {
                // wisefood/postgres:latest (pushed 2025-12-18), postgres 17.6
                POSTGRES: "wisefood/postgres@sha256:3f5ecc06a4cd74536ed3ff455cfba87537978513a41ca04e57bcc6fb6d4329a6",
                // wisefood/postgres-rw:patch (pushed 2026-08-25)
                RECIPEWRANGLER_DB: "wisefood/postgres-rw@sha256:df79ada92c56bed3a8f207f726073e21f8e5199aefe42bd1e5a32e3b48dd40fb",
                // wisefood/neo4j:latest (pushed 2026-08-25), Neo4j 5.24.2
                NEO4J: "wisefood/neo4j@sha256:f86d831a9a5a44ce46c0bbfa906a4384497154f2c34e245427ff53f82810a99b",
                // stelareu/minio:latest (pushed 2026-10-15), MinIO
                // RELEASE.2025-04-22T22-12-26Z. MinIO no longer publishes
                // images (quay.io/minio/minio stopped pulling in October), so
                // there is no official image to move to; mirroring this one
                // into the wisefood org is in the plan document.
                MINIO: "stelareu/minio@sha256:0f8318f17a82fe9549aad625d7c7b6ff582a9805806f91bc1b2c2834999031a7",
                // redis:7 (7.x, as pulled 2026-12-19)
                REDIS: "redis@sha256:19f8c410eb398a34e767a57c9fd37cb9fb6e8c7b34439db8e8b856d861c10669",
                // elasticsearch:8.14.3
                ELASTIC: "docker.elastic.co/elasticsearch/elasticsearch:8.14.3@sha256:96ae58e574cb40b2caf8bdebc6dda7b789e1fae7d56346cc83c288374e18b1c2",
                // wisefood/keycloak-init:latest (pushed 2026-10-26 11:50; the
                // auth-init-job ran at 11:53 that day)
                KEYCLOAK_INIT: "wisefood/keycloak-init@sha256:6e8c7cf0fc75404d30abb7f0db16f3a60baf068b9c6d9568017b61b90e66c000",
                // wisefood/elastic-init:latest = :2026.08.25 (es-init-job ran
                // 2026-08-25 16:37)
                ELASTIC_INIT: "wisefood/elastic-init@sha256:b7e02d06d32a11c085727931da8157a1d14f1d3564ac0e911270d30d950e10ea",
            },
        }
        + defaults,

    /*
    Here the library for each component is
    defined in order to use them for manifest
    generation later on. The services included
    here will be deployed in the K8s cluster.
    */
    components:: [
        import 'db.libsonnet',
        import 'api.libsonnet',
        import 'redis.libsonnet',
        import 'elastic.libsonnet',
        import 'catalog.libsonnet',
        import 'foodscholar.libsonnet',
        import 'recipewrangler.libsonnet',
        import 'foodchat.libsonnet',
        import 'ui.libsonnet',
        import 'neo4j.libsonnet',
        import 'keycloak.libsonnet',
        import 'minio.libsonnet',
        import 'ingress.libsonnet',
        import 'sysinit.libsonnet',
        import 'apisix-gw.libsonnet',
        import 'namespace.libsonnet',
        import 'alerts.libsonnet',
    ],
    /*
    Translate to manifests. This will call the
    manifest function of each component above,
    passing the PIM and Config as arguments. This
    will generate the manifests for all services.
    */
    manifests: g.generate_manifest($.pim, $.configuration, $.components)
}
