/*
 * MugshotAuth.bundle — Authorization Plugin (SecurityAgentPlugins).
 *
 * mugshotctl wraps selected administrator rights as
 *     { class = rule; k-of-n = 1; rule = (us.myong.mugshot.authorization.face, <original rule>) }
 * so macOS tries this plugin first. Any outcome other than a confirmed match
 * returns Deny, and authd falls through to the untouched Apple rule (password,
 * and Touch ID where the Mac supports it). Login and screen-lock rights are never wrapped.
 *
 * Mechanisms (all privileged, run by authorizationhost as root, no UI here):
 *   admin     ask the console user's Mugshot engine; allow only an administrator.
 *   selftest  allow without any check; used once by `mugshotctl` to prove the
 *             bundle loads before any real right is wrapped.
 *
 * Face ID replaces the password step, it does not add one: no chooser. The engine scans at
 * once and its HUD names the requesting app; the sealed liveness check (a deliberate head
 * turn) is what shows intent. Any miss falls through to the untouched Apple dialog.
 * The socket peer must be the engine signed with the same leaf certificate as
 * this bundle; a process running as the user cannot impersonate it.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <Security/AuthorizationPlugin.h>
#include <Security/Security.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <bsm/libbsm.h>
#include <membership.h>
#include <dlfcn.h>
#include <errno.h>
#include <grp.h>
#include <os/log.h>
#include <pwd.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include "../pam/engine_peer.h"

#define SOCK_SUFFIX "/Library/Application Support/faceid/faceid.sock"
/* Scan (8 s) + margin; + paired-Mac approval (35 s) only when the root seal requires it. A hung
 * engine therefore delays the native dialog by at most REPLY_TIMEOUT_S. */
#define REPLY_TIMEOUT_S 12
#define REPLY_TIMEOUT_PEER_S 50

static os_log_t mugshot_log(void) {
    static os_log_t handle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ handle = os_log_create("us.myong.mugshot", "authorization"); });
    return handle;
}

typedef enum { MechanismAdmin, MechanismSelftest, MechanismUnknown } MechanismKind;

typedef struct {
    const AuthorizationCallbacks *callbacks;
} Plugin;

typedef struct {
    Plugin *plugin;
    AuthorizationEngineRef engine;
    MechanismKind kind;
    /* The engine socket while a request is in flight, else -1. Deactivate shuts it down so a
     * dismissed dialog stops the scan at once; the lock keeps it from touching a reused fd. */
    pthread_mutex_t lock;
    int inflight;
    bool cancelled;  /* set by Deactivate; checked once connected, where shutdown starts to bite */
} Mechanism;

/* ---------- engine identity (shared with pam_faceid.so) ---------- */

static bool peer_is_engine(int fd, uid_t user) {
    MugshotPeerResult result = mugshot_check_engine_peer(fd, user, (const void *)&peer_is_engine);
    if (result == MugshotPeerUnsignedCaller)
        os_log_error(mugshot_log(), "plugin is not signed with a certificate; refusing");
    else if (result == MugshotPeerRejected)
        os_log_error(mugshot_log(), "engine identity rejected");
    /* Unlike the PAM module, an unsigned plugin never trusts anything. */
    return result == MugshotPeerTrusted;
}

/* ---------- console user ---------- */

static bool console_user(uid_t *uid, char *name, size_t size) {
    gid_t gid = 0;
    CFStringRef user = SCDynamicStoreCopyConsoleUser(NULL, uid, &gid);
    if (!user) return false;
    bool ok = CFStringGetCString(user, name, (CFIndex)size, kCFStringEncodingUTF8);
    CFRelease(user);
    return ok && *uid != 0 && strcmp(name, "loginwindow") != 0 && strcmp(name, "_mbsetupuser") != 0;
}

static bool is_admin(uid_t uid) {
    struct group *admin = getgrnam("admin");
    uuid_t user, group;
    int member = 0;
    if (!admin || mbr_uid_to_uuid(uid, user) != 0 || mbr_gid_to_uuid(admin->gr_gid, group) != 0) return false;
    return mbr_check_membership(user, group, &member) == 0 && member == 1;
}

/* ---------- engine request ---------- */

/* Hints are byte spans, not necessarily C strings. */
static size_t clean_hint(char out[121], const unsigned char *bytes, size_t length) {
    size_t n = 0;
    for (size_t i = 0; i < length && n < 120; ++i) {
        if (bytes[i] >= 32 && bytes[i] != 127) out[n++] = (char)bytes[i];
    }
    out[n] = 0;
    return n;
}

static size_t authorization_request(Mechanism *m, char *out, size_t capacity) {
    const AuthorizationValue *right = NULL, *client = NULL;
    const AuthorizationCallbacks *cb = m->plugin->callbacks;
    if (cb->GetHintValue(m->engine, "authorize-right", &right) != errAuthorizationSuccess ||
        cb->GetHintValue(m->engine, "client-path", &client) != errAuthorizationSuccess ||
        !right || !client || !right->data || !client->data || !right->length || !client->length)
        return (size_t)snprintf(out, capacity, "VERIFY_AUTHZ\n");
    const unsigned char *path = client->data;
    size_t path_length = client->length;
    while (path_length && path[path_length - 1] == 0) --path_length;
    size_t start = 0, end = path_length, component = 0;
    /* Pick the last .app path component, including paths inside its bundle. */
    bool found = false;
    for (size_t i = 0; i <= path_length; ++i) {
        if (i == path_length || path[i] == '/') {
            if (i - component >= 4 && memcmp(path + i - 4, ".app", 4) == 0) {
                start = component; end = i - 4; found = true;
            }
            if (!found) { start = component; end = i; }
            component = i + 1;
        }
    }
    char r[121], c[121];
    clean_hint(r, right->data, right->length);
    clean_hint(c, path + start, end - start);
    return (size_t)snprintf(out, capacity, "VERIFY_AUTHZ %s\t%s\n", r, c);
}

static bool engine_verifies(Mechanism *m, uid_t uid) {
    struct passwd *pw = getpwuid(uid);
    if (!pw || !pw->pw_dir) return false;
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    if (snprintf(address.sun_path, sizeof(address.sun_path), "%s%s", pw->pw_dir, SOCK_SUFFIX)
        >= (int)sizeof(address.sun_path)) return false;

    struct stat info;
    if (lstat(address.sun_path, &info) != 0 || !S_ISSOCK(info.st_mode) || info.st_uid != uid) {
        os_log(mugshot_log(), "engine socket unavailable for the console user");
        return false;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    struct timeval timeout = { .tv_sec = mugshot_seal_requires_peer(uid) ? REPLY_TIMEOUT_PEER_S : REPLY_TIMEOUT_S, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    /* A closed engine must yield EPIPE (then Deny), never kill authorizationhost:
     * a dead host returns an internal error and skips the native fallback. */
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    pthread_mutex_lock(&m->lock);
    m->inflight = fd;
    pthread_mutex_unlock(&m->lock);
    bool ok = false;
    bool connected = connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0;
    pthread_mutex_lock(&m->lock);
    bool cancelled = m->cancelled;
    pthread_mutex_unlock(&m->lock);
    if (connected && !cancelled && peer_is_engine(fd, uid)) {
        char request[256];
        size_t length = authorization_request(m, request, sizeof(request));
        if (length < sizeof(request) && write(fd, request, length) == (ssize_t)length) {
            char reply[16] = {0};
            ssize_t count = read(fd, reply, sizeof(reply) - 1);
            ok = mugshot_reply_is_ok(reply, count);
        }
    }
    pthread_mutex_lock(&m->lock);
    m->inflight = -1;
    close(fd);
    pthread_mutex_unlock(&m->lock);
    return ok;
}

/* ---------- hints ---------- */

static bool hint_uid(Mechanism *m, const char *key, uid_t *out) {
    const AuthorizationValue *value = NULL;
    if (m->plugin->callbacks->GetHintValue(m->engine, key, &value) != errAuthorizationSuccess || !value) return false;
    if (value->length != sizeof(uid_t) || !value->data) return false;
    memcpy(out, value->data, sizeof(uid_t));
    return true;
}

static void log_hint_string(Mechanism *m, const char *key) {
    const AuthorizationValue *value = NULL;
    if (m->plugin->callbacks->GetHintValue(m->engine, key, &value) == errAuthorizationSuccess
        && value && value->data && value->length > 0 && value->length < 1024) {
        os_log(mugshot_log(), "%{public}s=%{public}.*s", key, (int)value->length, (const char *)value->data);
    }
}

/* true only when the hint is present and equals `expected` (fails closed when absent). */
static bool hint_equals(Mechanism *m, const char *key, const char *expected) {
    const AuthorizationValue *value = NULL;
    if (m->plugin->callbacks->GetHintValue(m->engine, key, &value) != errAuthorizationSuccess
        || !value || !value->data || value->length == 0) return false;
    size_t length = value->length;
    const char *data = (const char *)value->data;
    if (data[length - 1] == '\0') length--;
    return length == strlen(expected) && memcmp(data, expected, length) == 0;
}

/* ---------- mechanisms ---------- */

static OSStatus finish(Mechanism *m, AuthorizationResult result) {
    return m->plugin->callbacks->SetResult(m->engine, result);
}

static OSStatus invoke_admin(Mechanism *m) {
    pthread_mutex_lock(&m->lock);
    m->cancelled = false;  /* a new invocation after a deactivate starts afresh */
    pthread_mutex_unlock(&m->lock);
    uid_t uid = 0;
    char name[256];
    if (!console_user(&uid, name, sizeof(name))) {
        os_log(mugshot_log(), "no console user; native prompt");
        return finish(m, kAuthorizationResultDeny);
    }
    /* Without a known client, or for another account (e.g. over SSH), keep the
     * native rule only: never grant the console user's approval to someone else. */
    uid_t client = 0;
    if (!hint_uid(m, "client-uid", &client)) {
        os_log(mugshot_log(), "no client uid hint; native prompt");
        return finish(m, kAuthorizationResultDeny);
    }
    /* Root clients are refused too: setuid helpers (security_authtrampoline) run as
     * root on behalf of any account, so uid 0 says nothing about who is asking. */
    if (client != uid) {
        os_log(mugshot_log(), "client is not the console user; native prompt");
        return finish(m, kAuthorizationResultDeny);
    }
    if (!is_admin(uid)) {
        os_log(mugshot_log(), "console user is not an administrator; native prompt");
        return finish(m, kAuthorizationResultDeny);
    }
    log_hint_string(m, "authorize-right");
    log_hint_string(m, "client-path");
    if (!engine_verifies(m, uid)) {
        os_log(mugshot_log(), "not verified; native prompt");
        return finish(m, kAuthorizationResultDeny);
    }

    /* Same identity values as a password login, so authd creates the credential for
     * the console user. The password itself is never known to this plugin. */
    struct passwd *pw = getpwuid(uid);
    if (!pw) {
        os_log_error(mugshot_log(), "no account record; native prompt");
        return finish(m, kAuthorizationResultDeny);
    }
    gid_t gid = pw->pw_gid;
    AuthorizationValue user = { strlen(name) + 1, name };
    AuthorizationValue uidValue = { sizeof(uid), &uid };
    AuthorizationValue gidValue = { sizeof(gid), &gid };
    const AuthorizationCallbacks *cb = m->plugin->callbacks;
    if (cb->SetContextValue(m->engine, "username", kAuthorizationContextFlagExtractable, &user) != errAuthorizationSuccess
        || cb->SetContextValue(m->engine, "uid", kAuthorizationContextFlagExtractable, &uidValue) != errAuthorizationSuccess
        || cb->SetContextValue(m->engine, "gid", kAuthorizationContextFlagExtractable, &gidValue) != errAuthorizationSuccess) {
        os_log_error(mugshot_log(), "could not set the credential context; native prompt");
        return finish(m, kAuthorizationResultDeny);
    }
    os_log(mugshot_log(), "authorized by Mugshot");
    return finish(m, kAuthorizationResultAllow);
}

static OSStatus MechanismInvoke(AuthorizationMechanismRef ref) {
    Mechanism *m = (Mechanism *)ref;
    switch (m->kind) {
    case MechanismSelftest:
        /* Only the installer's transient probe right may use this always-allow path. */
        return finish(m, hint_equals(m, "authorize-right", "us.myong.mugshot.authorization.selftest")
                          ? kAuthorizationResultAllow : kAuthorizationResultDeny);
    case MechanismAdmin: return invoke_admin(m);
    default: return finish(m, kAuthorizationResultDeny);
    }
}

static OSStatus MechanismCreate(AuthorizationPluginRef inPlugin, AuthorizationEngineRef inEngine,
                                AuthorizationMechanismId mechanismId, AuthorizationMechanismRef *outMechanism) {
    Mechanism *m = calloc(1, sizeof(Mechanism));
    if (!m) return errAuthorizationInternal;
    m->plugin = (Plugin *)inPlugin;
    m->engine = inEngine;
    if (strcmp(mechanismId, "admin") == 0) m->kind = MechanismAdmin;
    else if (strcmp(mechanismId, "selftest") == 0) m->kind = MechanismSelftest;
    else m->kind = MechanismUnknown;
    pthread_mutex_init(&m->lock, NULL);
    m->inflight = -1;
    m->cancelled = false;
    *outMechanism = m;
    return errAuthorizationSuccess;
}

static OSStatus MechanismDeactivate(AuthorizationMechanismRef ref) {
    Mechanism *m = (Mechanism *)ref;
    pthread_mutex_lock(&m->lock);
    m->cancelled = true;
    if (m->inflight >= 0) shutdown(m->inflight, SHUT_RDWR);  /* engine sees the disconnect, cancels */
    pthread_mutex_unlock(&m->lock);
    return m->plugin->callbacks->DidDeactivate(m->engine);
}

static OSStatus MechanismDestroy(AuthorizationMechanismRef ref) {
    pthread_mutex_destroy(&((Mechanism *)ref)->lock);
    free(ref);
    return errAuthorizationSuccess;
}

static OSStatus PluginDestroy(AuthorizationPluginRef ref) {
    free(ref);
    return errAuthorizationSuccess;
}

static AuthorizationPluginInterface interface = {
    kAuthorizationPluginInterfaceVersion,
    PluginDestroy,
    MechanismCreate,
    MechanismInvoke,
    MechanismDeactivate,
    MechanismDestroy,
};

__attribute__((visibility("default")))
OSStatus AuthorizationPluginCreate(const AuthorizationCallbacks *callbacks,
                                   AuthorizationPluginRef *outPlugin,
                                   const AuthorizationPluginInterface **outInterface) {
    if (!callbacks || !outPlugin || !outInterface) return errAuthorizationInternal;
    Plugin *plugin = calloc(1, sizeof(Plugin));
    if (!plugin) return errAuthorizationInternal;
    plugin->callbacks = callbacks;
    *outPlugin = plugin;
    *outInterface = &interface;
    return errAuthorizationSuccess;
}
