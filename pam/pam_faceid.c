/*
 * pam_faceid.so — délègue l'authentification à un daemon de reconnaissance
 * faciale tournant dans la session de l'utilisateur cible (socket Unix).
 *
 * Renvoie :
 *   PAM_SUCCESS           si le daemon répond "OK"
 *   PAM_AUTH_ERR          si le daemon répond "FAIL" (visage non reconnu)
 *   PAM_AUTHINFO_UNAVAIL  si le daemon/la socket est indisponible ou timeout
 *
 * Avec un contrôle "sufficient", AUTH_ERR et AUTHINFO_UNAVAIL laissent PAM
 * passer au module suivant (mot de passe). Impossible de se verrouiller dehors.
 */
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/time.h>
#include <pwd.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <unistd.h>
#include <os/log.h>
#include <errno.h>

#include "engine_peer.h"
#include <CoreFoundation/CoreFoundation.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <stdbool.h>
#include <utmpx.h>
#include <bsm/audit.h>
#include <bsm/audit_session.h>
#include <termios.h>
#include <sys/select.h>
#include <signal.h>
#include <time.h>
#include <OpenDirectory/OpenDirectory.h>
#include <dlfcn.h>
#include <dispatch/dispatch.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <security/pam_appl.h>
#include <security/pam_modules.h>

#define SOCK_SUFFIX "/Library/Application Support/faceid/faceid.sock"

/* Without this the module is invisible: the PAM rule is `sufficient`, so every failure
 * silently degrades to the password prompt and the user cannot tell whether the module
 * ran at all.
 *
 * os_log rather than syslog(3): on current macOS, syslog output at NOTICE is not
 * persisted by the unified logging system, so nothing shows up in `log show`. Errors are
 * always retained; the informational lines need `--info`.
 *
 *   log show --last 5m --info --predicate 'subsystem == "us.myong.mugshot"'
 */
#define FACEID_SUBSYSTEM "us.myong.mugshot"
static os_log_t faceid_log(void) {
    static os_log_t handle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ handle = os_log_create(FACEID_SUBSYSTEM, "pam"); });
    return handle;
}
/* Outcomes that end in a password prompt are logged as errors so they survive without
 * --info: those are the ones someone is looking for when nothing happens. */
/* Default level, not os_log_info: info-level messages live in a volatile memory buffer
 * and are gone by the time anyone runs `log show`. These few lines per sudo invocation
 * are the only trail explaining why authentication fell back to the password, so they
 * have to survive. */
#define FACEID_INFO(fmt, ...)  os_log(faceid_log(), fmt, ##__VA_ARGS__)
#define FACEID_FAIL(fmt, ...)  os_log_error(faceid_log(), fmt, ##__VA_ARGS__)
/* sudo : large (choix dans le modal + auth). écran verrouillé : court, pour
 * basculer vite sur le mot de passe si le daemon traîne. */
/* Seconds to wait for the engine before the native prompt: scan + teardown margin, plus the
 * paired-Mac approval (35 s) only when the root seal requires it. */
#define RECV_TIMEOUT_SLOW 12
#define RECV_TIMEOUT_FAST 7
#define RECV_TIMEOUT_PEER_SLOW 50
#define RECV_TIMEOUT_PEER_FAST 45


/* Connects to this user's engine, checks that it is the signed engine, and sends the request.
 * Returns the socket (the verdict is still to be read) or -1 when Face ID is unavailable. */
static int open_request(const char *home, uid_t uid, int fast, const char *verb, int *timeout_s) {
    char path[1024];
    if (snprintf(path, sizeof(path), "%s%s", home, SOCK_SUFFIX)
            >= (int)sizeof(path))
        return -1;

    struct sockaddr_un addr;
    /* A truncated path would name another socket: refuse instead. */
    if (strlen(path) >= sizeof(addr.sun_path))
        return -1;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;

    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);

    struct timeval tv;
    int peer_wait = mugshot_seal_requires_peer(uid);
    tv.tv_sec = fast ? (peer_wait ? RECV_TIMEOUT_PEER_FAST : RECV_TIMEOUT_FAST)
                     : (peer_wait ? RECV_TIMEOUT_PEER_SLOW : RECV_TIMEOUT_SLOW);
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    int nosigpipe = 1;   /* an engine that exits mid-request must not kill sudo */
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, sizeof(nosigpipe));

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        FACEID_FAIL("cannot reach the daemon at %s (%s); falling back to password",
                   path, strerror(errno));
        close(fd);
        return -1;
    }

    /* Only the signed Mugshot engine of this user may answer. An unsigned module cannot verify
     * the engine, so it never trusts a reply (like the authorization plugin): any process of
     * this user could otherwise bind the socket and answer OK. */
    MugshotPeerResult peer = mugshot_check_engine_peer(fd, uid, (const void *)&open_request);
    if (peer != MugshotPeerTrusted) {
        if (peer == MugshotPeerUnsignedCaller)
            FACEID_FAIL("pam_faceid.so has no signing certificate, so the engine cannot be verified; falling back to password");
        else
            FACEID_FAIL("the process behind %s is not the signed Mugshot engine; falling back to password", path);
        close(fd);
        return -1;
    }

    const char *cmd = verb ? verb : fast ? "VERIFY_LOCK\n" : "VERIFY_SUDO\n";
    size_t clen = strlen(cmd);
    if (write(fd, cmd, clen) != (ssize_t)clen) {
        close(fd);
        return -1;
    }
    *timeout_s = (int)tv.tv_sec;
    return fd;
}

/* Reads the engine's one-line verdict and closes the socket. */
static int read_reply(int fd, int timeout_s) {
    char buf[16];
    memset(buf, 0, sizeof(buf));
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);

    if (n <= 0) {
        FACEID_FAIL("daemon did not answer within %ds; falling back to password", timeout_s);
        return PAM_AUTHINFO_UNAVAIL;
    }
    if (mugshot_reply_is_ok(buf, n)) {
        FACEID_INFO("face recognised, authenticating");
        return PAM_SUCCESS;
    }
    if (strncmp(buf, "FAIL", 4) == 0) {
        FACEID_INFO("face not recognised; falling back to password");
        return PAM_AUTH_ERR;
    }
    FACEID_FAIL("unexpected answer from daemon; falling back to password");
    return PAM_AUTHINFO_UNAVAIL;
}

/* ---------- sudo: Face ID and the password at the same time ----------
 *
 * The scan runs while the password prompt is already on screen; whichever succeeds first
 * wins. The prompt reads the controlling terminal directly (echo off, canonical mode), so a
 * completed line and the engine's verdict can be awaited together with select(). A typed
 * password is verified through OpenDirectory (ODRecordVerifyPassword), the check
 * pam_opendirectory makes, under the directory's lockout policy; pam_opendirectory ignores a
 * token set by an earlier module, so it cannot simply be handed on. An empty line, a wrong
 * password, a signal or any error hands over to the rest of the stack (Touch ID, password). */

static volatile sig_atomic_t mugshot_signal = 0;
static void mugshot_on_signal(int sig) { mugshot_signal = sig; }

/* sudo blocks SIGINT and SIGQUIT around the PAM stack and lets them through only inside its own
 * password prompt. A module that waits must do the same, or Ctrl-C does nothing. */
enum { SIGNAL_COUNT = 7 };
static const int mugshot_signals[SIGNAL_COUNT] = { SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGTSTP, SIGTTIN, SIGTTOU };
typedef struct {
    struct sigaction previous[SIGNAL_COUNT];
    sigset_t handled, entry;   /* our signals; the caller's mask */
} mugshot_signal_state;

static void mugshot_signals_begin(mugshot_signal_state *state) {
    struct sigaction handler;
    memset(&handler, 0, sizeof(handler));
    handler.sa_handler = mugshot_on_signal;
    sigemptyset(&handler.sa_mask);
    sigemptyset(&state->handled);
    mugshot_signal = 0;
    for (int i = 0; i < SIGNAL_COUNT; i++) {
        sigaddset(&state->handled, mugshot_signals[i]);
        sigaction(mugshot_signals[i], &handler, &state->previous[i]);
    }
    sigprocmask(SIG_UNBLOCK, &state->handled, &state->entry);
}

/* Call with the handled signals blocked. Returns whether one arrived; it is raised again and
 * stays pending until the caller's mask lets it through: sudo's own handler (or the default)
 * then sees it. */
static bool mugshot_signals_end(const mugshot_signal_state *state) {
    int sig = mugshot_signal;
    mugshot_signal = 0;
    for (int i = 0; i < SIGNAL_COUNT; i++) sigaction(mugshot_signals[i], &state->previous[i], NULL);
    if (sig) raise(sig);
    sigprocmask(SIG_SETMASK, &state->entry, NULL);
    return sig != 0;
}

/* Sequential, for sudo: wait for the face verdict alone, but give up at once on Ctrl-C. */
static int wait_reply(int fd, int timeout_s) {
    mugshot_signal_state signals;
    mugshot_signals_begin(&signals);
    int result = PAM_AUTHINFO_UNAVAIL;
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    while (!mugshot_signal && fd < FD_SETSIZE) {
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (now.tv_sec - start.tv_sec >= timeout_s) {
            FACEID_FAIL("daemon did not answer within %ds; falling back to password", timeout_s);
            break;
        }
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(fd, &readable);
        struct timeval tick = { 0, 250000 };
        int ready = select(fd + 1, &readable, NULL, NULL, &tick);
        if (ready < 0 && errno != EINTR) break;
        if (ready > 0) { result = read_reply(fd, timeout_s); fd = -1; break; }
    }
    if (fd >= 0) close(fd);   /* the engine sees the disconnect and stops the scan */
    sigprocmask(SIG_BLOCK, &signals.handled, NULL);
    return mugshot_signals_end(&signals) ? PAM_AUTHINFO_UNAVAIL : result;
}

static bool mugshot_od_verify(const char *user, const char *password) {
    bool ok = false;
    CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault, user, kCFStringEncodingUTF8);
    /* Not copied: the caller wipes its buffer, a copy would stay behind in freed memory. */
    CFStringRef secret = CFStringCreateWithCStringNoCopy(kCFAllocatorDefault, password,
                                                         kCFStringEncodingUTF8, kCFAllocatorNull);
    ODNodeRef node = ODNodeCreateWithNodeType(kCFAllocatorDefault, kODSessionDefault,
                                              kODNodeTypeAuthentication, NULL);
    if (name && secret && node) {
        ODRecordRef record = ODNodeCopyRecord(node, kODRecordTypeUsers, name, NULL, NULL);
        if (record) {
            ok = ODRecordVerifyPassword(record, secret, NULL);
            CFRelease(record);
        }
    }
    if (node) CFRelease(node);
    if (secret) CFRelease(secret);
    if (name) CFRelease(name);
    return ok;
}

/* Is Touch ID configured for sudo (pam_tid.so in sudo_local or sudo, not commented out)? */
static bool mugshot_touchid_next(void) {
    const char *files[] = { "/etc/pam.d/sudo_local", "/etc/pam.d/sudo" };
    for (size_t i = 0; i < 2; i++) {
        FILE *f = fopen(files[i], "r");
        if (!f) continue;
        char line[512];
        bool found = false;
        while (!found && fgets(line, sizeof(line), f)) {
            const char *p = line;
            while (*p == ' ' || *p == '\t') p++;
            if (*p != '#' && strstr(p, "pam_tid.so")) found = true;
        }
        fclose(f);
        if (found) return true;
    }
    return false;
}

/* Puts the terminal back with the handled signals blocked, so a second Ctrl-C (or SIGTTOU)
 * cannot interrupt the restore and leave echo off. */
static void mugshot_restore_tty(int tty, const struct termios *saved, int when) {
    for (int attempt = 0; attempt < 5; attempt++) {
        if (tcsetattr(tty, when, saved) == 0) return;
        if (errno != EINTR) break;
    }
    FACEID_FAIL("could not restore the terminal settings");
}

#ifndef MUGSHOT_TEST_TOUCHID
/* LocalAuthentication, loaded only when used. Biometrics only (policy 1), for this account: 1019
 * is the option Apple's pam_tid passes the user's ID with, 2 the public reason. */
static void *mugshot_touchid_new(void) {
    if (!dlopen("/System/Library/Frameworks/LocalAuthentication.framework/LocalAuthentication", RTLD_NOW)) return NULL;
    id class = (id)objc_getClass("LAContext");
    SEL evaluate = sel_registerName("evaluatePolicy:options:error:");
    if (!class || !class_respondsToSelector((Class)class, evaluate)) return NULL;
    id context = ((id (*)(id, SEL))objc_msgSend)(class, sel_registerName("new"));
    /* No "Use Password" button: the terminal already asks for it. */
    if (context) ((void (*)(id, SEL, CFStringRef))objc_msgSend)(context, sel_registerName("setLocalizedFallbackTitle:"), CFSTR(""));
    return context;
}
static bool mugshot_touchid_evaluate(void *context, uid_t uid) {
    int reason_key = 2, user_key = 1019, user = (int)uid;
    const void *keys[] = { CFNumberCreate(NULL, kCFNumberIntType, &reason_key), CFNumberCreate(NULL, kCFNumberIntType, &user_key) };
    const void *values[] = { CFSTR("sudo"), CFNumberCreate(NULL, kCFNumberIntType, &user) };
    bool accepted = false;
    if (keys[0] && keys[1] && values[1]) {
        CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 2,
                                                     &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFErrorRef error = NULL;
        id result = options ? ((id (*)(id, SEL, long, CFDictionaryRef, CFErrorRef *))objc_msgSend)(
            (id)context, sel_registerName("evaluatePolicy:options:error:"), 1, options, &error) : NULL;
        accepted = result != NULL && error == NULL;
        if (!accepted) FACEID_INFO("Touch ID next to Face ID: not accepted (%ld)", error ? (long)CFErrorGetCode(error) : 0L);
        if (options) CFRelease(options);
    }
    if (keys[0]) CFRelease(keys[0]);
    if (keys[1]) CFRelease(keys[1]);
    if (values[1]) CFRelease(values[1]);
    return accepted;
}
static void mugshot_touchid_invalidate(void *context) {
    ((void (*)(id, SEL))objc_msgSend)((id)context, sel_registerName("invalidate"));
}
static void mugshot_touchid_release(void *context) {
    ((void (*)(id, SEL))objc_msgSend)((id)context, sel_registerName("release"));
}
#endif
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *pool);

/* Asks for Touch ID on another thread. `fd` gets one byte, '1' when accepted, then closes. */
typedef struct { void *context; int fd; } mugshot_touchid;
static mugshot_touchid mugshot_touchid_begin(uid_t uid) {
    mugshot_touchid touch = { NULL, -1 };
    /* PAM unloads this module when sudo is done: its code stays, should the thread still run. */
    Dl_info self;
    if (!dladdr((const void *)&mugshot_touchid_begin, &self) || !self.dli_fname) return touch;
#ifndef MUGSHOT_TEST_TOUCHID
    if (!dlopen(self.dli_fname, RTLD_NOW | RTLD_NODELETE)) return touch;
#endif
    void *context = mugshot_touchid_new();
    int ends[2];
    if (!context) return touch;
    if (pipe(ends) != 0) { mugshot_touchid_release(context); return touch; }
    fcntl(ends[0], F_SETFD, FD_CLOEXEC);
    fcntl(ends[1], F_SETFD, FD_CLOEXEC);
    fcntl(ends[1], F_SETNOSIGPIPE, 1);
    touch.context = context;
    touch.fd = ends[0];
    const int out = ends[1];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        void *pool = objc_autoreleasePoolPush();
        char verdict = mugshot_touchid_evaluate(context, uid) ? '1' : '0';
        (void)write(out, &verdict, 1);
        close(out);
        objc_autoreleasePoolPop(pool);
    });
    return touch;
}
/* The answer once `fd` is readable. Only a full, positive one accepts. */
static bool mugshot_touchid_accepted(mugshot_touchid *touch) {
    char verdict = '0';
    ssize_t n;
    do { n = read(touch->fd, &verdict, 1); } while (n < 0 && errno == EINTR);
    close(touch->fd);
    touch->fd = -1;
    return n == 1 && verdict == '1';
}
static bool mugshot_readable(int fd, int ms) {
    fd_set set;
    if (fd < 0 || fd >= FD_SETSIZE) return false;
    FD_ZERO(&set);
    FD_SET(fd, &set);
    struct timeval wait = { ms / 1000, (ms % 1000) * 1000 };
    return select(fd + 1, &set, NULL, NULL, &wait) > 0;
}
/* Something else answered, or nothing did: the panel closes. */
static void mugshot_touchid_end(mugshot_touchid *touch) {
    if (!touch->context) return;
    bool finished = touch->fd < 0;
    if (!finished) {
        mugshot_touchid_invalidate(touch->context);
        finished = mugshot_readable(touch->fd, 1000);
        close(touch->fd);
        touch->fd = -1;
    }
    /* Left alone while the thread may still use it. */
    if (finished) mugshot_touchid_release(touch->context);
    touch->context = NULL;
}

/* `parallel`: Touch ID is asked for at the same time. Otherwise, or when it cannot be, the stack's
 * own Touch ID rule follows the scan if `touchid_allowed`. */
static int concurrent_sudo(const char *user, uid_t uid, int fd, int timeout_s, bool touchid_allowed, bool parallel) {
    int tty = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (tty < 0) return wait_reply(fd, timeout_s);
    struct termios saved, quiet;
    if (tcgetattr(tty, &saved) != 0) { close(tty); return wait_reply(fd, timeout_s); }
    quiet = saved;
    quiet.c_lflag &= ~(tcflag_t)(ECHO | ECHONL);
    quiet.c_lflag |= ICANON;

    /* Ctrl-C and friends: put the terminal back first, then let sudo handle the signal. */
    mugshot_signal_state signals;
    mugshot_signals_begin(&signals);

    mugshot_touchid touch = { NULL, -1 };
    bool touchid_next = false;
    int result = PAM_AUTHINFO_UNAVAIL;
    int restore_mode = TCSAFLUSH;   /* discard what was typed unless it should carry over */
    char line[1024];
    size_t used = 0;
    memset(line, 0, sizeof(line));
    /* TCSADRAIN, not FLUSH: like sudo, keep a password typed ahead of the prompt. */
    if (tcsetattr(tty, TCSADRAIN, &quiet) != 0) goto restore;
    if (parallel) {
        touch = mugshot_touchid_begin(uid);
        if (touch.fd >= FD_SETSIZE) mugshot_touchid_end(&touch);
        /* No sensor, no finger enrolled or a closed lid is known at once. */
        if (mugshot_readable(touch.fd, 150) && mugshot_touchid_accepted(&touch)) {
            result = PAM_SUCCESS;
            goto restore;
        }
    }
    touchid_next = touchid_allowed && touch.fd < 0 && mugshot_touchid_next();
    const char *prompt = touch.fd >= 0 ? "Password, Face ID or Touch ID: " : touchid_next
        ? "Password or Face ID (Return for Touch ID): " : "Password or Face ID: ";
    (void)write(tty, prompt, strlen(prompt));

    bool face_pending = true;
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    for (;;) {
        if (mugshot_signal) break;
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        long elapsed_ms = (now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000;
        if (face_pending && elapsed_ms >= (long)timeout_s * 1000) {
            FACEID_INFO("face scan timed out");
            close(fd); fd = -1; face_pending = false;
            /* With Touch ID next, waiting for Return would hold it back: hand over now and
             * keep what was typed for the next prompt. Otherwise this prompt simply stays a
             * password prompt. */
            if (touchid_next) { restore_mode = TCSANOW; break; }
        }
        if (elapsed_ms >= 300000) break;   /* like sudo's password timeout: hand over */
        /* select(), not poll(): macOS poll() does not support terminals (POLLNVAL). */
        if (tty >= FD_SETSIZE || (face_pending && fd >= FD_SETSIZE)) break;
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(tty, &readable);
        int highest = tty;
        if (face_pending) { FD_SET(fd, &readable); if (fd > highest) highest = fd; }
        if (touch.fd >= 0) { FD_SET(touch.fd, &readable); if (touch.fd > highest) highest = touch.fd; }
        struct timeval tick = { 0, 250000 };
        int ready = select(highest + 1, &readable, NULL, NULL, &tick);
        if (ready < 0) { if (errno == EINTR) continue; break; }
        /* Cancelled or not recognised: the face and the password go on. */
        if (touch.fd >= 0 && FD_ISSET(touch.fd, &readable) && mugshot_touchid_accepted(&touch)) {
            FACEID_INFO("Touch ID next to Face ID: accepted");
            result = PAM_SUCCESS;
            break;
        }
        if (face_pending && FD_ISSET(fd, &readable)) {
            int verdict = read_reply(fd, timeout_s);   /* closes fd */
            fd = -1; face_pending = false;
            if (verdict == PAM_SUCCESS) { result = PAM_SUCCESS; break; }
            if (touchid_next) { restore_mode = TCSANOW; break; }
            /* Not recognised: the prompt stays for the password. */
        }
        if (FD_ISSET(tty, &readable)) {
            ssize_t n = read(tty, line + used, sizeof(line) - 1 - used);
            if (n <= 0) break;
            used += (size_t)n;
            char *newline = memchr(line, '\n', used);
            if (newline || used >= sizeof(line) - 1) {
                if (newline) *newline = '\0'; else line[used] = '\0';
                if (line[0] == '\0') {
                    result = PAM_AUTHINFO_UNAVAIL;   /* Return alone: Touch ID / password */
                } else if (mugshot_od_verify(user, line)) {
                    /* Same check as pam_opendirectory, under the directory's lockout policy. */
                    FACEID_INFO("password typed at the Face ID prompt accepted");
                    result = PAM_SUCCESS;
                } else {
                    /* pam_opendirectory ignores a token set by an earlier module, so macOS asks
                     * once more within this sudo attempt (each wrong password counts in OD). */
                    FACEID_INFO("password typed at the Face ID prompt rejected; macOS asks again");
                    result = PAM_AUTH_ERR;
                }
                break;
            }
        }
    }
    (void)write(tty, "\n", 1);

restore:
    memset_s(line, sizeof(line), 0, sizeof(line));
    sigprocmask(SIG_BLOCK, &signals.handled, NULL);
    mugshot_restore_tty(tty, &saved, restore_mode);
    close(tty);
    mugshot_touchid_end(&touch);
    if (fd >= 0) close(fd);   /* the engine sees the disconnect and stops the scan */
    return mugshot_signals_end(&signals) ? PAM_AUTHINFO_UNAVAIL : result;
}

/* The caller's audit session, set by the kernel and launchd: sshd starts a remote one without
 * graphic access, the console login one with it. User code cannot change these flags. */
static bool mugshot_console_session(void) {
    auditinfo_addr_t info;
    memset(&info, 0, sizeof(info));
    if (getaudit_addr(&info, sizeof(info)) != 0) return false;
    return (info.ai_flags & AU_SESSION_FLAG_IS_REMOTE) == 0
        && (info.ai_flags & AU_SESSION_FLAG_HAS_GRAPHIC_ACCESS) != 0;
}

/* The session's terminal, as login/sshd recorded it in utmpx (root-owned, unlike the
 * environment): sshd stores the remote host there, Terminal stores none. No terminal at all
 * (sudo -S from a pipe, ssh host sudo ...) cannot be told apart from a remote one: refused. */
static bool mugshot_local_tty(void) {
    char tty_buf[128];
    const char *tty = NULL;
    for (int fd = 0; fd <= 2 && !tty; fd++) {
        if (isatty(fd) && ttyname_r(fd, tty_buf, sizeof(tty_buf)) == 0) tty = tty_buf;
    }
    if (!tty) return false;
    if (strncmp(tty, "/dev/", 5) == 0) tty += 5;
    bool local = true;
    setutxent();
    struct utmpx *entry;
    while ((entry = getutxent()) != NULL) {
        if (entry->ut_type != USER_PROCESS) continue;
        if (strncmp(entry->ut_line, tty, sizeof(entry->ut_line)) != 0) continue;
        if (entry->ut_host[0] != '\0') local = false;
    }
    endutxent();
    return local;
}

/* The order chosen in Mugshot's settings for sudo. Only the order of prompts depends on it,
 * never whether authentication is required, so the user's own engine may tell it. */
typedef enum { SUDO_TOGETHER, SUDO_FACE_FIRST, SUDO_TOUCHID_FIRST, SUDO_OFF } mugshot_sudo_mode;

static mugshot_sudo_mode mugshot_query_sudo_mode(const char *home, uid_t uid) {
    int timeout_s = 0;
    int fd = open_request(home, uid, 0, "SUDO_MODE\n", &timeout_s);
    if (fd < 0) return SUDO_OFF;              /* no trusted engine: nothing to scan with */
    struct timeval tv = { 2, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    char buf[32];
    memset(buf, 0, sizeof(buf));
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return SUDO_TOGETHER;         /* an older engine: the default order */
    if (strncmp(buf, "MODE off", 8) == 0) return SUDO_OFF;
    if (strncmp(buf, "MODE face-first", 15) == 0) return SUDO_FACE_FIRST;
    if (strncmp(buf, "MODE touchid-first", 18) == 0) return SUDO_TOUCHID_FIRST;
    return SUDO_TOGETHER;
}

/* Touch ID before Face ID: run Apple's own pam_tid with this handle. Missing module, no
 * sensor, closed lid or cancel all come back as a failure and the scan goes on. */
static bool mugshot_touchid_first(pam_handle_t *pamh, int flags) {
    void *lib = dlopen("/usr/lib/pam/pam_tid.so.2", RTLD_NOW | RTLD_LOCAL);
    if (!lib) return false;
    typedef int (*auth_fn)(pam_handle_t *, int, int, const char **);
    auth_fn authenticate = (auth_fn)dlsym(lib, "pam_sm_authenticate");
    int rc = authenticate ? authenticate(pamh, flags, 0, NULL) : PAM_AUTHINFO_UNAVAIL;
    dlclose(lib);
    FACEID_INFO("Touch ID first: %s", rc == PAM_SUCCESS ? "accepted" : "not accepted");
    return rc == PAM_SUCCESS;
}

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags,
                                   int argc, const char **argv) {
    (void)flags;

    /* argument "lock" (dans /etc/pam.d/screensaver) => mode écran verrouillé
     * (échec rapide, pas de modal). */
    int fast = 0;
    for (int i = 0; i < argc; i++)
        if (strcmp(argv[i], "lock") == 0) fast = 1;

    const char *user = NULL;
    if (pam_get_user(pamh, &user, NULL) != PAM_SUCCESS || user == NULL) {
        FACEID_FAIL("PAM did not provide a user; falling back to password");
        return PAM_AUTHINFO_UNAVAIL;
    }

    /* The socket lives in the *calling* user's home. If PAM hands us the target account
     * (root) instead, there is nothing to talk to, which is worth seeing in the log. */
    struct passwd pw_entry;
    struct passwd *pw = NULL;
    char pw_buf[4096];
    if (getpwnam_r(user, &pw_entry, pw_buf, sizeof(pw_buf), &pw) != 0 || pw == NULL || pw->pw_dir == NULL) {
        FACEID_FAIL("no home directory for user '%s'; falling back to password", user);
        return PAM_AUTHINFO_UNAVAIL;
    }

    FACEID_INFO("invoked for user '%s' (home %s)", user, pw->pw_dir);
    if (!fast) {
        const void *service = NULL;
        if (pam_get_item(pamh, PAM_SERVICE, &service) != PAM_SUCCESS || !service ||
            (strcmp(service, "sudo") != 0 && strcmp(service, "sudo-i") != 0)) {
            return PAM_AUTHINFO_UNAVAIL;
        }
        /* The camera sees whoever sits at this Mac: a remote session (SSH) or a user who does not own
         * the console must not borrow that face. Best effort; the password path stays available. */
        const void *rhost = NULL;
        struct stat console;
        if ((pam_get_item(pamh, PAM_RHOST, &rhost) == PAM_SUCCESS && rhost && *(const char *)rhost) ||
            getenv("SSH_CONNECTION") || getenv("SSH_TTY") ||
            !mugshot_local_tty() ||
            !mugshot_console_session() ||
            stat("/dev/console", &console) != 0 || console.st_uid != pw->pw_uid) {
            FACEID_INFO("remote or non-console session; falling back to password");
            return PAM_AUTHINFO_UNAVAIL;
        }
    }
    if (!fast) {
        mugshot_sudo_mode mode = mugshot_query_sudo_mode(pw->pw_dir, pw->pw_uid);
        if (mode == SUDO_OFF) {
            FACEID_INFO("Face ID for sudo is off; macOS asks as usual");
            return PAM_AUTHINFO_UNAVAIL;
        }
        bool tty = isatty(STDIN_FILENO);
        if (mode == SUDO_TOUCHID_FIRST && tty && mugshot_touchid_first(pamh, flags))
            return PAM_SUCCESS;
        if (mode != SUDO_FACE_FIRST && tty) {
            /* sudo in a terminal: scan, password prompt and (mode "together") Touch ID at once. Touch ID already had
             * its turn when it went first, so the scan does not hand over to it (an empty or
             * wrong line still runs the rest of the stack, pam_tid included if configured). */
            int timeout_s = 0;
            int fd = open_request(pw->pw_dir, pw->pw_uid, 0, NULL, &timeout_s);
            if (fd < 0) return PAM_AUTHINFO_UNAVAIL;
            /* sudo -A shows no panel, as in Apple's module. */
            const void *askpass = NULL;
            bool panel = pam_get_data(pamh, "askpass-enabled", &askpass) != PAM_SUCCESS;
            return concurrent_sudo(user, pw->pw_uid, fd, timeout_s, mode != SUDO_TOUCHID_FIRST,
                                   mode == SUDO_TOGETHER && panel);
        }
    }
    if (fast) {
        /* A password already typed at the lock screen is checked right away, not after a scan. */
        const void *typed = NULL;
        if (pam_get_item(pamh, PAM_AUTHTOK, &typed) == PAM_SUCCESS && typed && *(const char *)typed) {
            FACEID_INFO("a password was typed; no scan");
            return PAM_AUTHINFO_UNAVAIL;
        }
    }
    int timeout_s = 0;
    int fd = open_request(pw->pw_dir, pw->pw_uid, fast, NULL, &timeout_s);
    if (fd < 0) return PAM_AUTHINFO_UNAVAIL;
    return fast ? read_reply(fd, timeout_s) : wait_reply(fd, timeout_s);
}

PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags,
                              int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}
