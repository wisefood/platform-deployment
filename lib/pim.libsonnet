##########################################
## The Platform Independent Model ########
##########################################
# This structure contains parameters     #
# that wont change when deploying the    #
# cluster among different platforms.     #
##########################################


{
  ###########################
  ## TCP PORTS  #############
  ###########################
  ports: {
    REDIS: 6379,
    DATAPUSHER: 8800,
    DB: 5432,
    KEYCLOAK: 8080,
    MINIO:9001,
    MINIOAPI:9000,
    MONGO:27017,
    CATALOG: 8000,
    CHROMA: 8000,
    NEO4J: 7474,
    NEO4J_BOLT: 7687,
    ELASTIC: 9200,
    API: 8000,
    UI: 80,
    FOODSCHOLAR: 8001,
    RECIPEWRANGLER: 8001,
    FOODCHAT: 8000,
    APISIX: 9080
  },
  

  ###########################
  ## KEYCLOAK  ##############
  ###########################
  keycloak: {
    DB_TYPE: 'postgres',
    KEYCLOAK_ADMIN: 'admin',
    JDBC_PARAMS: 'useSsl=false',
    KC_HTTP_ENABLED: "true",
    KC_HEALTH_ENABLED: "true",
    REALM: 'master',
    KC_WISEFOOD_PUBLIC_CLIENT_ID: "wisefood-ui",
    KC_WISEFOOD_PRIVATE_CLIENT_ID: "wisefood-api",
    KC_FOODSCHOLAR_CLIENT_ID: "foodscholar",
    KC_RECIPEWRANGLER_CLIENT_ID: "recipewrangler",
    KC_FOODCHAT_CLIENT_ID: "foodchat",
    KC_MINIO_CLIENT_ID: "minio",
    KC_HOSTNAME_BACKCHANNEL_DYNAMIC: "true",
  },

  kafka: {
    KAFKA_BROKER_1_URL: "kafka-cluster:19092",
    KAFKA_BROKER_2_URL: "kafka-cluster:29092",
  },

  catalog: { 
    ES_DIM: '384',
    MINIO_BUCKET: 'catalog',
  },
  
  api: {
    MINIO_BUCKET: 'system',
  },

  ###########################
  ## GUEST ACCESS  ##########
  ###########################
  # Ephemeral guest accounts minted by wisefood-api (realm role 'guest').
  # TTL_SECONDS bounds a guest's lifetime; the API's reaper deletes the
  # Keycloak user, household and chat sessions after expiry.
  guest: {
    ENABLED: true,
    TTL_SECONDS: 24 * 3600,
    MAX_ACTIVE: 200,
  },

  ###########################
  ## OBSERVABILITY  #########
  ###########################
  # Cross-cutting switches, injected into every service.
  #
  # LOG_FORMAT: 'json' emits one object per line and preserves the extra=...
  # fields the text formatters silently drop; 'text' keeps the human-readable
  # stdout. Every service also stamps the request's correlation id
  # (X-Request-Id, assigned by the gateway and forwarded on every proxied call)
  # onto each line, in both formats — that is not optional and has no flag.
  #
  # ANALYTICS_ENABLED: the platform-wide switch for *recording user activity*.
  # Off means no activity events are stored and the ingest endpoints accept and
  # discard. Correlation ids and structured logs are not analytics and are
  # unaffected. Leave false until the analytics schema is applied and the
  # consent copy is live.
  observability: {
    LOG_FORMAT: 'json',
    ANALYTICS_ENABLED: true,
    // How silence is read for a user who has never answered the analytics
    // question. 'opt_in' records their activity without their identity;
    // 'opt_out' attributes it until they say otherwise. Left at the
    // conservative reading until the project decides — see section 7 of
    // docs/ANALYTICS_AUDIT_AND_PLAN.md.
    ANALYTICS_CONSENT_MODE: 'opt_in',
    // Keep the platform Postgres from filling with events. Applied by a
    // retention job, not by the database.
    ANALYTICS_RETENTION_DAYS: 365,
    // Where services report activity, and where they read the platform
    // switches. The flags URL is derived from this one by the client, so the
    // two cannot drift.
    ANALYTICS_INGEST_URL: 'http://wisefood-api:' + std.toString($.ports.API) + '/rest/api/v1/analytics/internal/events',
    // What to call this deploy. Stamped on every error and every browser
    // session, so a failure can be tied to the release that introduced it and
    // a group that stops appearing after a bump is visibly fixed.
    //
    // Every image is tagged :latest, so there is no tag to read this from —
    // it has to be set here and bumped when you roll. A stale value is worse
    // than none: it attributes a new fault to an old release. If you would
    // rather not maintain it, set it to '' and the column stays NULL, which
    // costs only the regression view.
    WISEFOOD_RELEASE: '2026-09-04',
    // Country of a browser session, resolved locally from a MaxMind GeoLite2
    // database instead of by shipping every visitor's IP to a lookup API.
    // The file lives on a small PVC and is fetched by an init container when
    // the `maxmind-license-key` secret is present; when it is not, the
    // container logs one line and the API runs with the country column
    // NULL. Never a reason for the pod not to start.
    // Store only the /24 (IPv4) or /48 (IPv6) network a client sits on, never
    // the whole address. That is what the analytics documentation promises
    // ("The IP address is never stored"), and it is enough to place a session
    // on a map without telling two households apart.
    //
    // This was `true` for the pilot, so experts could recognise their own
    // test sessions. Turned off 24 Dec 2026 (audit AN-4): consent stripping
    // never removed the address, erasure missed guests' and non-consenting
    // visitors' rows, and every expert could see each visit's exact IP next
    // to its searches for 365 days. Addresses already stored stay whole until
    // the one-off truncation in docs/security-plan-2026-12.md is run.
    ANALYTICS_KEEP_FULL_IP: false,
    GEOIP_DB_PATH: '/geoip/GeoLite2-Country.mmdb',
    // Refetch when the file on the volume is older than this. MaxMind
    // republishes twice a week; a month is plenty for country-level answers.
    GEOIP_MAX_AGE_DAYS: 30,
  },

  ###########################
  ## FLOWS  #################
  ###########################
  # Interactive walkthroughs (flows.sh), rendered client-side by the UI.
  #
  # ORG_ID is the only switch that matters: the UI plugin returns early when it
  # resolves empty, so an unset value disables every tour without a code
  # change. The tours themselves are authored in the Flows dashboard
  # (app.flows.sh), not here — see flows.sh in the wisefood-ui repo for the
  # step-by-step spec and the data-flows anchors it points at.
  #
  # API_URL is deliberately empty. The SDK requests fixed paths under
  # /v2/sdk/*, and empty makes the UI point those at its own origin, where
  # nginx reverse-proxies them to api.flows-cloud.com. Keeping the calls
  # first-party is what stops Brave Shields and Firefox ETP classifying them
  # as a third-party tracker and blocking them — which showed up as a blur
  # overlay with no tour content. Only set this to reach Flows directly and
  # bypass the proxy.
  flows: {
    ORG_ID: 'dc7f41f1-e34d-40f4-afe0-59189ebc62c2',
    ENVIRONMENT: 'production',
    API_URL: '',
  },

  ###########################
  ## LANGFUSE  ##############
  ###########################
  langfuse: {
    LANGFUSE_BASE_URL: "http://langfuse-web.langfuse.svc.cluster.local:3000",
  },

  ###########################
  ## DATABASE  ##############
  ###########################
  db: {
    POSTGRES_HOST: 'db',
    POSTGRES_PORT: 5432,
    POSTGRES_DEFAULT_DB: 'postgres',
    POSTGRES_USER: 'postgres',
    WISEFOOD_DB: 'wisefood',
    WISEFOOD_USER: 'wisefood',
    WISEFOOD_SCHEMA: 'wisefood',
    // Dedicated database for the FoodChat session store (owned by the wisefood user)
    FOODCHAT_DB: 'foodchat',
    KEYCLOAK_USER: 'keycloak',
    KEYCLOAK_SCHEMA: 'keycloak',
  },
}