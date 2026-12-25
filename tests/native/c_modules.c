/*
 * The two C modules as sudo and authorizationhost drive them, without either: the sources are
 * compiled in with the engine, the account and the signature check replaced. No camera, no
 * privileges, no password.
 */
#include <assert.h>
#include <pwd.h>
#include <sys/wait.h>
#include <util.h>

#ifdef TEST_PAM
/* Touch ID replaced: answers after a while, or once it is cancelled. */
#include <stdatomic.h>
#include <stdbool.h>
#include <unistd.h>
#define MUGSHOT_TEST_TOUCHID
static bool touch_wanted, touch_answer;
static int touch_ms;                    /* negative: no sensor */
static atomic_int touch_cancelled, touch_released;
static void *mugshot_touchid_new(void) { return touch_ms < 0 ? NULL : (void *)&touch_ms; }
static bool mugshot_touchid_evaluate(void *context, uid_t uid) {
    (void)context;
    if (uid != 4242) return false;
    for (int i = 0; i < touch_ms / 10; i++) { if (touch_cancelled) return false; usleep(10000); }
    return touch_answer;
}
static void mugshot_touchid_invalidate(void *context) { (void)context; touch_cancelled = 1; }
static void mugshot_touchid_release(void *context) { (void)context; touch_released++; }
#include "../../pam/pam_faceid.c"

static double seconds(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }

static volatile sig_atomic_t sudo_saw = 0;
static void sudo_handler(int sig) { sudo_saw = sig; }

/* Like sudo: SIGINT and SIGQUIT blocked, own handler. Exit code: 0 as expected. */
static int child(bool terminal, const char *answer, int expected, int expected_signal) {
    alarm(4);   /* a wait nothing can interrupt fails here, not after minutes */
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = sudo_handler;
    sigaction(SIGINT, &action, NULL);
    sigset_t block, before, after;
    sigemptyset(&block); sigaddset(&block, SIGINT); sigaddset(&block, SIGQUIT);
    sigprocmask(SIG_BLOCK, &block, NULL);
    sigprocmask(SIG_BLOCK, NULL, &before);
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) return 10;
    if (answer) (void)write(pair[1], answer, strlen(answer));
    int rc = terminal ? concurrent_sudo("nobody", 4242, pair[0], 5, false, touch_wanted) : wait_reply(pair[0], 5);
    if (touch_wanted && touch_ms >= 0 && touch_released != 1) return 15;   /* no panel is left behind */
    sigprocmask(SIG_BLOCK, NULL, &after);
    if (memcmp(&before, &after, sizeof(before)) != 0) return 11;   /* the caller's mask is back */
    if (sudo_saw) return 12;                                      /* still pending, as sudo expects */
    sigprocmask(SIG_UNBLOCK, &block, NULL);
    if (sudo_saw != expected_signal) return 13;
    return rc == expected ? 0 : 14;
}

static void scenario(const char *name, bool terminal, const char *answer, const char *typed, int expected, int sig) {
    int master;
    double start = seconds();
    pid_t pid = forkpty(&master, NULL, NULL, NULL);
    assert(pid >= 0);
    if (pid == 0) _exit(child(terminal, answer, expected, sig));
    usleep(400000);
    if (typed) assert(write(master, typed, strlen(typed)) == (ssize_t)strlen(typed));
    int status = 0;
    /* Keep the terminal drained, or the child's writes and exit could wait for us. */
    char sink[256];
    while (read(master, sink, sizeof(sink)) > 0) {}
    assert(waitpid(pid, &status, 0) == pid);
    close(master);
    double took = seconds() - start;
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0 || took > 2.5) {
        fprintf(stderr, "FAIL %s: status %d, %.2fs\n", name, WIFEXITED(status) ? WEXITSTATUS(status) : -status, took);
        exit(1);
    }
}

int main(void) {
    scenario("Ctrl-C at the prompt", true, NULL, "\x03", PAM_AUTHINFO_UNAVAIL, SIGINT);
    scenario("Ctrl-C during a scan without prompt", false, NULL, "\x03", PAM_AUTHINFO_UNAVAIL, SIGINT);
    scenario("Return hands over", true, NULL, "\n", PAM_AUTHINFO_UNAVAIL, 0);
    scenario("face at the prompt", true, "OK\n", NULL, PAM_SUCCESS, 0);
    scenario("face without prompt", false, "OK\n", NULL, PAM_SUCCESS, 0);
    scenario("no match without prompt", false, "FAIL\n", NULL, PAM_AUTH_ERR, 0);
    touch_wanted = true;
    (touch_ms = 700, touch_answer = true);
    scenario("Touch ID during the scan", true, NULL, NULL, PAM_SUCCESS, 0);
    scenario("Touch ID after the face was not recognised", true, "FAIL\n", NULL, PAM_SUCCESS, 0);
    touch_ms = 0;
    scenario("Touch ID at once", true, NULL, NULL, PAM_SUCCESS, 0);
    touch_ms = 60000;
    scenario("the face closes the Touch ID panel", true, "OK\n", NULL, PAM_SUCCESS, 0);
    scenario("so does Return", true, NULL, "\n", PAM_AUTHINFO_UNAVAIL, 0);
    scenario("and Ctrl-C", true, NULL, "\x03", PAM_AUTHINFO_UNAVAIL, SIGINT);
    (touch_ms = 200, touch_answer = false);
    scenario("a refused finger leaves the prompt", true, NULL, "\n", PAM_AUTHINFO_UNAVAIL, 0);
    touch_ms = -1;
    scenario("no sensor", true, "OK\n", NULL, PAM_SUCCESS, 0);
    puts("pam module: ok");
}
#else
static struct passwd *test_getpwuid(uid_t uid);
#define getpwuid test_getpwuid
#include "../../authplugin/MugshotAuth.c"
#undef getpwuid

static char home[64];
static struct passwd account;
static struct passwd *test_getpwuid(uid_t uid) { account.pw_uid = uid; account.pw_dir = home; return &account; }

static int results, deactivated;
static AuthorizationResult last;
static OSStatus set_result(AuthorizationEngineRef e, AuthorizationResult r) { (void)e; results++; last = r; return 0; }
static OSStatus did_deactivate(AuthorizationEngineRef e) { (void)e; deactivated++; return 0; }
static const char *right_name = "us.myong.mugshot.authorization.selftest";
static OSStatus get_hint(AuthorizationEngineRef e, AuthorizationString key, const AuthorizationValue **out) {
    (void)e;
    static AuthorizationValue value;
    if (strcmp(key, "authorize-right") != 0) return errAuthorizationInternal;
    value.data = (void *)right_name; value.length = strlen(right_name);
    *out = &value;
    return 0;
}
static const AuthorizationEngineRef engine = (AuthorizationEngineRef)&results;   /* never dereferenced */
static void turn(double s) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, s, false); }

int main(void) {
    /* Hints: control characters dropped, never cut inside a character. */
    char out[121];
    unsigned char korean[150];
    for (int i = 0; i < 150; i += 3) memcpy(korean + i, "\xED\x95\x9C", 3);
    assert(clean_hint(out, korean, 150) == 120);
    assert(clean_hint(out, (const unsigned char *)"a\xED\x95\x9C\n", 5) == 4);
    unsigned char shifted[151];
    shifted[0] = 'a'; memcpy(shifted + 1, korean, 150);
    assert(clean_hint(out, shifted, 151) == 118 && strlen(out) == 118);

    AuthorizationCallbacks callbacks;
    memset(&callbacks, 0, sizeof(callbacks));
    callbacks.SetResult = set_result;
    callbacks.DidDeactivate = did_deactivate;
    callbacks.GetHintValue = get_hint;
    AuthorizationPluginRef plugin;
    const AuthorizationPluginInterface *api;
    assert(AuthorizationPluginCreate(&callbacks, &plugin, &api) == 0);

    AuthorizationMechanismRef probe;
    assert(api->MechanismCreate(plugin, engine, "selftest", &probe) == 0);
    assert(api->MechanismInvoke(probe) == 0);
    turn(0.3);
    assert(results == 1 && last == kAuthorizationResultAllow);
    right_name = "system.preferences";
    assert(api->MechanismInvoke(probe) == 0 && results == 2 && last == kAuthorizationResultDeny);
    api->MechanismDestroy(probe);

    /* An engine that never answers: starting returns at once, cancelling hangs up on it. */
    snprintf(home, sizeof(home), "/tmp/mugshot-c-XXXXXX");
    assert(mkdtemp(home));
    char path[256];
    snprintf(path, sizeof(path), "%s/Library", home); mkdir(path, 0700);
    snprintf(path, sizeof(path), "%s/Library/Application Support", home); mkdir(path, 0700);
    snprintf(path, sizeof(path), "%s/Library/Application Support/faceid", home); mkdir(path, 0700);
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    snprintf(address.sun_path, sizeof(address.sun_path), "%s%s", home, SOCK_SUFFIX);
    int server = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(bind(server, (struct sockaddr *)&address, sizeof(address)) == 0 && listen(server, 4) == 0);

    for (int destroy = 0; destroy < 2; destroy++) {
        AuthorizationMechanismRef m;
        assert(api->MechanismCreate(plugin, engine, "admin", &m) == 0);
        int before = results;
        assert(request_start((Mechanism *)m, getuid()));
        assert(((Mechanism *)m)->request != NULL && results == before);
        if (destroy) api->MechanismDestroy(m);
        else { assert(api->MechanismDeactivate(m) == 0 && deactivated == 1 && !((Mechanism *)m)->request); }
        turn(0.3);
        assert(results == before);   /* no result for a cancelled mechanism */
        if (!destroy) api->MechanismDestroy(m);
    }
    /* An engine without our signature is refused, and that is a Deny: the native prompt. */
    AuthorizationMechanismRef m;
    assert(api->MechanismCreate(plugin, engine, "admin", &m) == 0);
    int before = results;
    assert(request_start((Mechanism *)m, getuid()));
    turn(1.0);
    assert(results == before + 1 && last == kAuthorizationResultDeny);
    api->MechanismDestroy(m);
    api->PluginDestroy(plugin);

    close(server);
    unlink(address.sun_path);
    for (char *cut; strlen(address.sun_path) > strlen(home) && (cut = strrchr(address.sun_path, '/')); ) { *cut = 0; rmdir(address.sun_path); }
    puts("authorization plug-in: ok");
}
#endif
