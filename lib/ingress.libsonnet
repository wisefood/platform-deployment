//
//  An ingress definition for WiseFood deployments.
//

local k = import "k.libsonnet";

local ing = k.networking.v1.ingress;
local ingrule = k.networking.v1.ingressRule;
local ingpath = k.networking.v1.httpIngressPath;
local ingtls = k.networking.v1.ingressTLS;
local dns = import "dns.libsonnet";

local standard_annotations =  {
    "nginx.ingress.kubernetes.io/proxy-connect-timeout": "60s",
};

local letsencrypt_annotations = {
    "cert-manager.io/cluster-issuer": "letsencrypt-production",
    "nginx.ingress.kubernetes.io/ssl-redirect": "true",
};

local http_ingress(name, annotations, host, paths) = 
    ing.new(name)
    + ing.metadata.withAnnotations(standard_annotations + annotations)
    + ing.spec.withIngressClassName("nginx")
    + ing.spec.withRules(
        ingrule.withHost(host)
        + ingrule.http.withPaths(paths)
    )
;

local https_ingress_lets_encrypt(name, annotations, host, paths, tls_name, issue_cert=true) = 
    ing.new(name)
    + ing.metadata.withAnnotations(standard_annotations
        // Only the host's main Ingress asks cert-manager for the
        // certificate. The others name the same Secret: two Ingresses
        // claiming one Certificate make cert-manager fight over it.
        + (if issue_cert then letsencrypt_annotations else { "nginx.ingress.kubernetes.io/ssl-redirect": "true" })
        + annotations)
    + ing.spec.withIngressClassName("nginx")
    + ing.spec.withRules(
        ingrule.withHost(host)
        + ingrule.http.withPaths(paths)
    )
    + ing.spec.withTls([
        ingtls.withHosts([host])
        + ingtls.withSecretName(tls_name),
    ])
;

local tls_secret_name(pim, ingress_name) =  pim.namespace+'-'+ingress_name+'-tls';

local transform_paths(paths) = [
    ingpath.withPath(p[0])
    + ingpath.withPathType(p[1])
    + ingpath.backend.service.withName(p[2])
    + ingpath.backend.service.port.withName(p[3])

    for p in paths
];

// tls_name: override the derived TLS secret name. Used where an
// ingress adopts a pre-existing certificate secret, and by the extra
// Ingresses of a host (issue_cert=false), which reuse its certificate.
local ingress(pim, config, name, annotations, host, paths, tls_name=null, issue_cert=true) =
    if (config.dns.SCHEME == 'http')
    then http_ingress(name, annotations, host, transform_paths(paths))
    else https_ingress_lets_encrypt(name, annotations, host, transform_paths(paths),
        if tls_name != null then tls_name else tls_secret_name(pim, name), issue_cert)
;

/*
    The public host (demo.wisefood-project.eu) is split into several
    Ingresses so that each kind of traffic gets its own limits (24 Dec 2026,
    audit IN-16 / GW-1 / AN-3). ingress-nginx merges them into one server;
    annotations apply per Ingress, i.e. per path.

    Until then one Ingress let 1920 MB bodies through, unbuffered, to every
    path. FastAPI reads a whole body into memory before authentication runs,
    so one anonymous POST could exhaust the API pod, and the analytics ingest
    could be fed hundreds of MB per request.

      path                         body   request buffering
      UI (/, /app, flows SDK)      10m    on
      /rest (gateway)              2m     on
      /rest/api/v1/images (POST)   8m     on    images are capped at 5 MB
      /dc (data catalog)           10m    on
      /dc/api/v1/artifacts/upload  1100m  off   artifacts are capped at 1 GB

    With request buffering on, nginx reads the whole (bounded) body before it
    opens the upstream connection: the pods never hold a half-sent request,
    and a slow client ties up nginx rather than a uvicorn worker. The upload
    path keeps it off so a 1 GB file is not spooled to the ingress node's
    disk first.

    Response buffering stays off on /rest and /dc: chats and the knowledge
    graph stream (SSE).

    Every path keeps the per-client limits it had (25 req/s average with a x5
    burst, 40 concurrent connections). They are counted per Ingress, so
    splitting gives each kind of traffic its own budget: a page load full of
    static assets no longer eats into the API's.

    Client address (audit GW-9): the controller runs with ingress-nginx
    defaults (use-forwarded-headers and compute-full-forwarded-for both off,
    see the ingress-nginx-controller ConfigMap), so it REPLACES any
    X-Forwarded-For a client sends with the address it accepted the
    connection from, and sets X-Real-IP to the same. Upstreams therefore see
    exactly one, trustworthy, X-Forwarded-For entry; taking the right-most
    one stays correct if compute-full-forwarded-for is ever turned on. Never
    turn on use-forwarded-headers without proxy-real-ip-cidr naming the
    proxy in front: it would make the client's own header the address.
    Both are controller-wide settings (cluster `server` project), not
    per-Ingress annotations.
*/
local app_annotations = {
    "nginx.ingress.kubernetes.io/x-forwarded-prefix": "/$1",
    "nginx.ingress.kubernetes.io/rewrite-target": "/$2",
    "nginx.ingress.kubernetes.io/proxy-connect-timeout": "120s",
    "nginx.ingress.kubernetes.io/proxy-read-timeout": "120s",
    "nginx.ingress.kubernetes.io/proxy-request-buffering": "on",
    // Per-client-IP rate limits (guest access makes the app
    // reachable anonymously). limit-rps is averaged per second
    // with a x5 burst allowance by default.
    "nginx.ingress.kubernetes.io/limit-rps": "25",
    "nginx.ingress.kubernetes.io/limit-connections": "40",
};
local streaming = { "nginx.ingress.kubernetes.io/proxy-buffering": "off" };
local body(size) = { "nginx.ingress.kubernetes.io/proxy-body-size": size };

{
    generate_manifest(pim, config): {

        // S3 API only. The MinIO console lives on its own host
        // (see ingress_s3_console) so that console routes can never
        // be confused with bucket/object paths.
        ingress_s3: ingress(pim, config,
            "s3",
            annotations = {
                "nginx.ingress.kubernetes.io/proxy-body-size": "5120m",
                "nginx.ingress.kubernetes.io/proxy-http-version": "1.1",
                "nginx.ingress.kubernetes.io/proxy-chunked-transfer-encoding": "off",
                "nginx.ingress.kubernetes.io/proxy-set-header": "Host $http_host; X-Real-IP $remote_addr; X-Forwarded-For $proxy_add_x_forwarded_for; X-Forwarded-Proto $scheme;",
                "nginx.ingress.kubernetes.io/proxy-set-headers": "Connection '';",
                // Set on the live Ingress for multi-GB `mc` transfers and
                // missing here, so an apply would have dropped them.
                "nginx.ingress.kubernetes.io/proxy-read-timeout": "600",
                "nginx.ingress.kubernetes.io/proxy-send-timeout": "600",
            },
            host = dns.s3_domain(config),
            paths = [
                ["/", "Prefix", "minio", "minio-minapi"]
            ]
        ),

        // MinIO console, served at the root of a dedicated host.
        ingress_s3_console: ingress(pim, config,
            "minio-console",
            annotations = {
                "nginx.ingress.kubernetes.io/proxy-body-size": "5120m",
                "nginx.ingress.kubernetes.io/proxy-http-version": "1.1",
                "nginx.ingress.kubernetes.io/proxy-chunked-transfer-encoding": "off",
                // The console keeps a websocket open for object/bucket events.
                "nginx.ingress.kubernetes.io/proxy-read-timeout": "600",
                "nginx.ingress.kubernetes.io/proxy-send-timeout": "600",
            },
            host = dns.s3_console_domain(config),
            paths = [
                ["/", "Prefix", "minio", "minio-minio"]
            ],
            // Keep the cert secret the pre-Tanka ingress already owns,
            // so adopting it does not trigger a re-issue.
            tls_name = "s3-wisefood-gr-tls"
        ),

        ingress_kc: ingress(pim, config,
            "kc",
            annotations = {},
            host = dns.kc_domain(config),
            paths = [
                ["/", "Prefix", "keycloak", "keycloak-kc"]
            ]
        ),

        // The endpoints that take passwords and refresh tokens get a
        // per-client rate limit (audit IN-16); the rest of Keycloak (themes,
        // account pages, discovery, certs) does not need one. 10 req/s with
        // the default x5 burst is far above what one person signing in or a
        // browser refreshing its token needs. Platform services fetch their
        // tokens from keycloak:8080 inside the cluster, not through here.
        ingress_kc_auth: ingress(pim, config,
            "kc-auth",
            annotations = {
                "nginx.ingress.kubernetes.io/limit-rps": "10",
                "nginx.ingress.kubernetes.io/limit-connections": "20",
            },
            host = dns.kc_domain(config),
            paths = [
                ["/realms/" + pim.keycloak.REALM + "/protocol/openid-connect/token", "Prefix", "keycloak", "keycloak-kc"],
                ["/realms/" + pim.keycloak.REALM + "/login-actions", "Prefix", "keycloak", "keycloak-kc"],
            ],
            tls_name = tls_secret_name(pim, "kc"),
            issue_cert = false
        ),

        // The app itself: the UI and the Flows SDK paths. Name and
        // certificate unchanged.
        //
        // Security headers (X-Content-Type-Options, X-Frame-Options,
        // Referrer-Policy, CSP) are set by the UI image's nginx, not here:
        // per-Ingress response headers need the controller-wide
        // global-allowed-response-headers setting, and snippets are disabled
        // on this controller. HSTS comes from the controller's defaults.
        ingress: ingress(pim, config,
            "wisefood",
            annotations = app_annotations + streaming + body("10m"),
            host = dns.root_domain(config), 
            paths = [
            ["/", "Prefix", "wisefood-ui", "ui-ui"], 
            ["/app(/|$)(.*)", "ImplementationSpecific", "wisefood-ui", "ui-ui"],
            // The Flows SDK asks for these two at the ORIGIN ROOT, not under
            // /app: it builds requests as new URL("/v2/sdk/...", apiUrl), and
            // a leading slash discards whatever path apiUrl carries. They
            // cannot be moved under /app from the app side.
            //
            // Without an entry here they fall to the "/" Prefix rule above,
            // and rewrite-target "/$2" — which is set for the whole resource
            // — collapses them to "/" because that rule captures nothing. The
            // SDK's POST then arrives at the pod as POST /, lands on the
            // static SPA location and nginx answers 405, so no tour is ever
            // fetched. The empty first group is what makes the shared "/$2"
            // rewrite reproduce the path unchanged: $1 is "", $2 is the whole
            // "v2/sdk/..." tail. The pod's own nginx proxies it on to
            // api.flows-cloud.com from there.
            ["/()(v2/sdk/.*)", "ImplementationSpecific", "wisefood-ui", "ui-ui"],
            // Live block updates. Same rewrite problem, and additionally the
            // pod's nginx has no /ws/sdk location yet, so this will 404 at the
            // pod until the image gains one. Harmless meanwhile: tours render
            // off the REST call above and only lose dashboard hot-updates.
            ["/()(ws/sdk/.*)", "ImplementationSpecific", "wisefood-ui", "ui-ui"],
            ]
        ),

        // The gateway. 2m covers every JSON body it takes; the gateway is
        // getting its own 1 MB guard (audit GW-1), this is the outer one.
        ingress_rest: ingress(pim, config,
            "wisefood-rest",
            annotations = app_annotations + streaming + body("2m"),
            host = dns.root_domain(config),
            paths = [
                ["/rest(/|$)(.*)", "ImplementationSpecific", "wisefood-api", "api-api"],
            ],
            tls_name = tls_secret_name(pim, "wisefood"),
            issue_cert = false
        ),

        // POST /api/v1/images: PNG/JPEG up to 5 MB (admin and expert only).
        // Anchored, so only the upload itself gets the larger body; reads
        // of /images/{id} and /images/preview fall to the rule above. Longer
        // regex paths are matched first, whatever Ingress they are in.
        ingress_rest_images: ingress(pim, config,
            "wisefood-rest-images",
            annotations = app_annotations + streaming + body("8m"),
            host = dns.root_domain(config),
            paths = [
                ["/rest(/)(api/v1/images/?)$", "ImplementationSpecific", "wisefood-api", "api-api"],
            ],
            tls_name = tls_secret_name(pim, "wisefood"),
            issue_cert = false
        ),

        // The data catalog. Its JSON writes (guides, guidelines, textbooks)
        // fit in 10m; files go through the upload route below.
        ingress_dc: ingress(pim, config,
            "wisefood-dc",
            annotations = app_annotations + streaming + body("10m"),
            host = dns.root_domain(config),
            paths = [
                ["/dc(/|$)(.*)", "ImplementationSpecific", "data-catalog", "catalog-dc"],
            ],
            tls_name = tls_secret_name(pim, "wisefood"),
            issue_cert = false
        ),

        // POST /api/v1/artifacts/upload: files up to 1 GB (admin and expert
        // only). Streamed (request buffering off) and held to a handful of
        // requests per client: the catalog still reads an upload into memory
        // before storing it.
        ingress_dc_upload: ingress(pim, config,
            "wisefood-dc-upload",
            annotations = app_annotations + streaming + body("1100m") + {
                "nginx.ingress.kubernetes.io/proxy-request-buffering": "off",
                "nginx.ingress.kubernetes.io/limit-rps": "2",
                "nginx.ingress.kubernetes.io/limit-connections": "4",
            },
            host = dns.root_domain(config),
            paths = [
                ["/dc(/)(api/v1/artifacts/upload)$", "ImplementationSpecific", "data-catalog", "catalog-dc"],
            ],
            tls_name = tls_secret_name(pim, "wisefood"),
            issue_cert = false
        ),
    }    
}
