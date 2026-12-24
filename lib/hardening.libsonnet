/*
    Pod hardening shared by every WiseFood workload: security contexts,
    probe builders and container sizing.

    Added 24 Dec 2026 after the wf-prod infrastructure audit (findings IN-7,
    IN-8, IN-12). The presets below are chosen per IMAGE, not per service,
    because what an image does as it starts decides what it can live without:

      nonRoot        the image runs as a numeric non-root user (Keycloak 1000,
                     Elasticsearch 1000, Redis 999 when told to). Nothing
                     needs a capability, and the kubelet refuses to start the
                     container as root.
      rootNoCaps     the image runs as root but never changes user, and only
                     writes files it owns (the Python services, wait4x, the
                     init jobs, MinIO). Root without capabilities cannot load
                     modules, open raw sockets, mknod, chroot or override
                     file permissions on someone else's files.
      rootDropsPriv  the image starts as root, fixes ownership of its data
                     directory, then switches to its own user (Postgres via
                     su-exec, Neo4j via su-exec behind tini, nginx workers).
                     It keeps exactly the capabilities that start-up needs.

    Not done here, on purpose:
      - runAsNonRoot on root images. Forcing a uid onto an image built for
        root breaks the first write to a root-owned path (model caches,
        /mnt/tmp, the nginx html directory). That needs image changes first:
        see docs/security-plan-2026-12.md (IN-12).
      - readOnlyRootFilesystem, for the same reason.
      - runAsNonRoot on FoodChat. Its image runs as the non-root user
        `foodchat`, but a NAME: the kubelet cannot verify a name is non-root
        and would refuse to start it. It still gets rootNoCaps.

    Every preset sets allowPrivilegeEscalation: false (no setuid binary or
    file capability can raise privileges; su-exec/gosu only DROP them, which
    still works) and the runtime's default seccomp profile, which is the
    profile `docker run` applies to these same images everywhere else.
*/

local k = import "k.libsonnet";
local container = k.core.v1.container;

local seccomp = { seccompProfile: { type: "RuntimeDefault" } };

{
    securityContext:: {
        nonRoot(uid=null)::
            container.securityContext.withRunAsNonRoot(true)
            + (if uid != null then container.securityContext.withRunAsUser(uid) + container.securityContext.withRunAsGroup(uid) else {})
            + container.securityContext.withAllowPrivilegeEscalation(false)
            + container.securityContext.capabilities.withDrop(["ALL"])
            + { securityContext+: seccomp },

        rootNoCaps()::
            container.securityContext.withAllowPrivilegeEscalation(false)
            + container.securityContext.capabilities.withDrop(["ALL"])
            + { securityContext+: seccomp },

        // `add` lists what the image's entrypoint needs while it is still
        // root: CHOWN/FOWNER/DAC_OVERRIDE to fix ownership of its data
        // directory, SETUID/SETGID to switch to its own user.
        rootDropsPriv(add)::
            container.securityContext.withAllowPrivilegeEscalation(false)
            + container.securityContext.capabilities.withDrop(["ALL"])
            + container.securityContext.capabilities.withAdd(add)
            + { securityContext+: seccomp },
    },

    // Postgres (official image, alpine): the entrypoint chowns PGDATA and
    // the socket directory, then su-exec's to `postgres`. Postgres then IS
    // PID 1, so the kubelet's SIGTERM reaches it directly.
    POSTGRES_CAPS:: ["CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"],
    // Neo4j: the same, plus KILL. tini stays PID 1 as root and forwards
    // SIGTERM to the server, which runs as `neo4j`; signalling another
    // user's process needs CAP_KILL, and without it Neo4j would never hear
    // the shutdown and be killed uncleanly at the end of the grace period.
    NEO4J_CAPS:: self.POSTGRES_CAPS + ["KILL"],
    // nginx: the master (root) creates its temp directories and chowns them
    // to the `nginx` user, binds :80, then starts workers as `nginx` and
    // signals them to stop or reload (KILL, for the same reason as Neo4j).
    NGINX_CAPS:: ["CHOWN", "DAC_OVERRIDE", "SETGID", "SETUID", "NET_BIND_SERVICE", "KILL"],
    // MinIO runs as root and never switches user. It needs no capability
    // for files it created itself; DAC_OVERRIDE/FOWNER/CHOWN stay so that an
    // object restored onto the volume by some other uid is still readable.
    MINIO_CAPS:: ["CHOWN", "DAC_OVERRIDE", "FOWNER"],

    // A digest-pinned image cannot change, so it is pulled only when the
    // node lacks it (a registry outage then cannot stop a database from
    // restarting). A tag can move, so it keeps being pulled on every start.
    pullPolicy(image)::
        container.withImagePullPolicy(
            if std.length(std.findSubstr("@sha256:", image)) > 0 then "IfNotPresent" else "Always"),

    // Pod level: no service-account token in pods that never call the
    // Kubernetes API (all of them except the Keycloak bootstrap job).
    noServiceAccountToken(kind)::
        kind.spec.template.spec.withAutomountServiceAccountToken(false),

    /*
        Sizing. `requests` are what the scheduler reserves and what the
        kubelet protects under memory pressure; `limits` are the ceiling.
        CPU is never limited (throttling a request half-way helps nobody on
        these nodes); memory always is, so one runaway process can no longer
        take the node and its co-tenants with it.
    */
    resources(cpu, memory, memoryLimit, extra={})::
        container.resources.withRequestsMixin({ cpu: cpu, memory: memory } + extra)
        + container.resources.withLimitsMixin({ memory: memoryLimit }),

    /*
        Probes.

        startup    holds the other two back until the process has come up
                   once, however long that takes (JVM warm-up, crash
                   recovery, a model download). Its period x threshold is
                   the longest start we tolerate before restarting.
        readiness  decides whether the Service sends traffic. A rollout
                   only removes the old pod once the new one is ready, so
                   this is what stops a deploy from cutting users off.
        liveness   restarts a process that is wedged. Kept cheap and
                   lenient: it never checks dependencies (restarting a pod
                   does not bring a database back), and a busy worker gets
                   minutes, not seconds, before it is killed.
    */
    http(path, port):: { httpGet: { path: path, port: port, scheme: "HTTP" } },
    tcp(port):: { tcpSocket: { port: port } },
    exec(command):: { exec: { command: command } },

    probes(startup=null, readiness=null, liveness=null)::
        (if startup != null then { startupProbe: startup } else {})
        + (if readiness != null then { readinessProbe: readiness } else {})
        + (if liveness != null then { livenessProbe: liveness } else {}),

    // period x failures, written out where they are used so the budget is
    // readable at the call site.
    timing(period, failures, timeout=5, initialDelay=0)::
        { periodSeconds: period, failureThreshold: failures, timeoutSeconds: timeout }
        + (if initialDelay > 0 then { initialDelaySeconds: initialDelay } else {}),
}
