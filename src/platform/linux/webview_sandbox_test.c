/* The WebView sandbox check against the production GTK host: gtk_host.c
 * is compiled into this harness with WebKitGTK, and its seams point the
 * check at stand-in bwrap, sysctl, apparmor_parser and pkexec scripts, so
 * no AppArmor setting, display or administrator is needed. It checks that
 *
 *  - bwrap's result decides: a bwrap that sets up its namespaces leaves the
 *    host ready for good; one that fails blocks it, with bwrap's message;
 *  - the check is skipped where WebKit starts no bwrap (sandbox turned off
 *    by the user, Flatpak, Snap);
 *  - while blocked, a main WebView's load creates no WebView and reports
 *    launch_failed on the next loop turn, each load once; a child WebView's
 *    creation fails; placement calls neither re-run bwrap nor report;
 *  - the explanation comes once, offering the install only when AppArmor
 *    restricts user namespaces and pkexec and apparmor_parser exist;
 *  - the profile is Ubuntu's userns shape attached to the launch path (the
 *    AppImage file inside an AppImage, else the executable), refused for
 *    paths a profile cannot carry or that do not exist;
 *  - the root script takes only the profile's name and the path, checks
 *    both again, writes the same profile the host shows, checks that it
 *    parses, installs and loads it, and installs nothing otherwise;
 *  - Allow (through the explanation) runs pkexec with the script, the name
 *    and the path and SHELL=/bin/sh; after a success the app restarts once
 *    this process has exited; a dismissed prompt stays quiet and any other
 *    failure, 127 included, is reported with pkexec's message;
 *  - a reload of a main WebView the check turned away checks again.
 *
 * Exit status 0 means every check passed. */
#include "gtk_host.c"

static int failures;
static int checks;

#define CHECK(condition, ...)                                   \
    do {                                                        \
        checks++;                                               \
        if (!(condition)) {                                     \
            failures++;                                         \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            fprintf(stderr, __VA_ARGS__);                       \
            fprintf(stderr, "\n");                              \
        }                                                       \
    } while (0)

static char *dir;

static char *in_dir(const char *name) {
    return g_build_filename(dir, name, NULL);
}

static void write_script(const char *name, const char *body) {
    char *path = in_dir(name);
    char *text = g_strdup_printf("#!/bin/sh\n%s\n", body);
    g_file_set_contents(path, text, -1, NULL);
    g_chmod(path, 0755);
    g_free(text);
    g_free(path);
}

static void write_text(const char *name, const char *text) {
    char *path = in_dir(name);
    g_file_set_contents(path, text, -1, NULL);
    g_free(path);
}

static char *read_text(const char *name) {
    char *path = in_dir(name);
    char *text = NULL;
    if (!g_file_get_contents(path, &text, NULL, NULL)) text = NULL;
    g_free(path);
    return text;
}

static int count_lines(const char *name) {
    char *text = read_text(name);
    int lines = 0;
    for (char *c = text; c && *c; c++) lines += *c == '\n';
    g_free(text);
    return lines;
}

/* What the seams received. */
static int explained;
static char *explained_title;
static char *explained_detail;
static int explained_installable;
static int install_failures;
static int install_failed_code;
static char *install_failed_message;
static int explain_choice;
static char **relaunched;
static int events;
static native_sdk_gtk_event_t last_event;
static char last_label[16];

static int on_explain(native_sdk_gtk_host_t *host, const char *title, const char *detail, int installable) {
    (void)host;
    explained++;
    g_free(explained_title);
    g_free(explained_detail);
    explained_title = g_strdup(title);
    explained_detail = g_strdup(detail);
    explained_installable = installable;
    return explain_choice;
}

static void on_install_failed(native_sdk_gtk_host_t *host, int exit_code, const char *message) {
    (void)host;
    install_failures++;
    install_failed_code = exit_code;
    g_free(install_failed_message);
    install_failed_message = g_strdup(message);
}

static void on_relaunch(native_sdk_gtk_host_t *host, char **argv) {
    (void)host;
    g_strfreev(relaunched);
    relaunched = g_strdupv(argv);
}

static void on_event(void *context, const native_sdk_gtk_event_t *event) {
    (void)context;
    if (event->kind != NATIVE_SDK_GTK_EVENT_WEBVIEW_PROCESS_GONE) return;
    events++;
    last_event = *event;
    snprintf(last_label, sizeof(last_label), "%.*s", (int)event->view_label_len, event->view_label);
}

static void drain_loop(void) {
    for (int i = 0; i < 50; i++) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        g_usleep(2000);
    }
}

static int dummy_widget;

/* A host as far as the sandbox paths reach: one window whose widgets are
 * never touched while the sandbox is blocked (the check comes first). */
static native_sdk_gtk_host_t *blocked_host(void) {
    native_sdk_gtk_host_t *host = calloc(1, sizeof(native_sdk_gtk_host_t));
    host->app_name = g_strdup("Sandbox Test");
    host->bundle_id = g_strdup("dev.native-sdk.sandbox test");
    host->callback = on_event;
    host->windows[0].id = 1;
    host->windows[0].host = host;
    host->windows[0].gtk_window = (GtkWindow *)&dummy_widget;
    host->windows[0].stack_root = (GtkWidget *)&dummy_widget;
    host->window_count = 1;
    static char *origins[] = { (char *)"https://example.com" };
    host->allowed_origins = origins;
    host->allowed_origins_count = 1;
    return host;
}

static void free_host(native_sdk_gtk_host_t *host) {
    native_sdk_release_web_sandbox(host);
    g_free(host->app_name);
    g_free(host->bundle_id);
    free(host);
}

static void load_main(native_sdk_gtk_host_t *host) {
    const char html[] = "<p>sandbox</p>";
    native_sdk_gtk_load_window_webview(host, 1, html, sizeof(html) - 1, 1, "", 0, "", 0, "", 0, 0);
}

static void reset_seen(void) {
    explained = 0;
    explained_installable = -1;
    explain_choice = 0;
    install_failures = 0;
    install_failed_code = 0;
    events = 0;
    g_strfreev(relaunched);
    relaunched = NULL;
}

static void check_profiles(void) {
    char *name = native_sdk_apparmor_profile_name("dev.native-sdk.vue example/x");
    CHECK(strcmp(name, "native-sdk.dev.native-sdk.vue_example_x") == 0, "profile name keeps [A-Za-z0-9._-] only, got %s", name);
    g_free(name);
    name = native_sdk_apparmor_profile_name("");
    CHECK(strcmp(name, "native-sdk.app") == 0, "an empty bundle id names the profile native-sdk.app, got %s", name);
    g_free(name);

    char *profile = native_sdk_apparmor_profile("native-sdk.x", "/home/u/Apps/Vue Example-1.0 \xe6\xb5\x8b.AppImage");
    CHECK(profile != NULL, "a path with spaces and UTF-8 fits a profile");
    CHECK(profile && strstr(profile, "abi <abi/4.0>,\ninclude <tunables/global>\n"), "the profile declares the 4.0 ABI and the global tunables");
    CHECK(profile && strstr(profile, "profile native-sdk.x \"/home/u/Apps/Vue Example-1.0 \xe6\xb5\x8b.AppImage\" flags=(unconfined) {\n  userns,\n"), "the profile grants userns, unconfined, attached to the quoted path:\n%s", profile ? profile : "(null)");
    CHECK(profile && strstr(profile, "include if exists <local/native-sdk.x>"), "the profile takes local additions like Ubuntu's");
    g_free(profile);
    const char *refused[] = { "relative/App.AppImage", "/a/\"quoted\".AppImage", "/a/glob*.AppImage", "/a/{x}.AppImage", "/a/@{HOME}.AppImage", "/a/new\nline", "/a/back\\slash", "/a/q?.AppImage", "/a/[x].AppImage", "/a/^x" };
    for (size_t i = 0; i < sizeof(refused) / sizeof(refused[0]); i++) {
        char *none = native_sdk_apparmor_profile("native-sdk.x", refused[i]);
        CHECK(none == NULL, "no profile for a path it cannot carry literally: %s", refused[i]);
        g_free(none);
    }

    char *args[] = { (char *)"--flag", (char *)"x y", NULL };
    char **argv = native_sdk_relaunch_argv("/a/App.AppImage", args);
    const char *expected[] = { "/bin/sh", "-c", "cat >/dev/null; exec \"$@\" </dev/null", "sh", "/a/App.AppImage", "--flag", "x y", NULL };
    int same = 1;
    for (int i = 0; expected[i] || argv[i]; i++) {
        if (!expected[i] || !argv[i] || strcmp(expected[i], argv[i]) != 0) same = 0;
        if (!expected[i] || !argv[i]) break;
    }
    CHECK(same, "the restart waits for this process, then runs the launch path with the arguments");
    g_strfreev(argv);
}

/* The waiter itself: it starts the app only once the pipe's write end, which
 * only the old process holds, is closed. */
static void check_waiter(void) {
    write_script("relaunched-app", "printf '%s\\n' \"$@\" > \"$TEST_DIR/relaunched.args\"");
    char *app = in_dir("relaunched-app");
    char *args[] = { (char *)"--flag", (char *)"x y", NULL };
    char **argv = native_sdk_relaunch_argv(app, args);
    int hold = -1;
    CHECK(g_spawn_async_with_pipes(NULL, argv, NULL, G_SPAWN_DEFAULT, NULL, NULL, NULL, &hold, NULL, NULL, NULL), "the waiter starts");
    g_usleep(300000);
    char *early = read_text("relaunched.args");
    CHECK(early == NULL, "the app does not start while the old process holds the pipe");
    g_free(early);
    close(hold);
    char *late = NULL;
    for (int i = 0; i < 200 && !late; i++) {
        g_usleep(10000);
        late = read_text("relaunched.args");
    }
    CHECK(late && strcmp(late, "--flag\nx y\n") == 0, "once it closes, the app starts with the arguments, got %s", late ? late : "(null)");
    g_free(late);
    g_strfreev(argv);
    g_free(app);
}

static void check_launch_path(void) {
    char *self = g_file_read_link("/proc/self/exe", NULL);
    char *self_dir = g_path_get_dirname(self);
    g_unsetenv("APPIMAGE");
    g_unsetenv("APPDIR");
    char *path = native_sdk_launch_path();
    CHECK(path && strcmp(path, self) == 0, "outside an AppImage the launch path is the executable, got %s", path ? path : "(null)");
    g_free(path);
    g_setenv("APPIMAGE", "/home/u/App.AppImage", TRUE);
    g_setenv("APPDIR", self_dir, TRUE);
    path = native_sdk_launch_path();
    CHECK(path && strcmp(path, "/home/u/App.AppImage") == 0, "inside the AppImage's mount the launch path is the AppImage, got %s", path ? path : "(null)");
    g_free(path);
    g_setenv("APPDIR", "/tmp/.mount_elsewhere", TRUE);
    path = native_sdk_launch_path();
    CHECK(path && strcmp(path, self) == 0, "an APPIMAGE inherited from another app is ignored, got %s", path ? path : "(null)");
    g_free(path);
    g_setenv("APPDIR", "/", TRUE);
    path = native_sdk_launch_path();
    CHECK(path && strcmp(path, self) == 0, "an APPDIR of / matches no AppImage mount, got %s", path ? path : "(null)");
    g_free(path);
    char *partial = g_strndup(self_dir, strlen(self_dir) - 1);
    g_setenv("APPDIR", partial, TRUE);
    path = native_sdk_launch_path();
    CHECK(path && strcmp(path, self) == 0, "APPDIR must end at a directory boundary, got %s", path ? path : "(null)");
    g_free(path);
    g_free(partial);
    g_unsetenv("APPIMAGE");
    g_unsetenv("APPDIR");
    g_free(self);
    g_free(self_dir);
}

static void check_probe(void) {
    char *ok = in_dir("bwrap-ok");
    char *blocked = in_dir("bwrap-blocked");
    char *quiet = in_dir("bwrap-quiet");
    char *error = NULL;
    native_sdk_sandbox_seams.bwrap = ok;
    CHECK(native_sdk_sandbox_probe(&error) == 1 && error == NULL, "a bwrap that sets up its namespaces passes");
    native_sdk_sandbox_seams.bwrap = blocked;
    CHECK(native_sdk_sandbox_probe(&error) == 0, "a bwrap that cannot fails");
    CHECK(error && strcmp(error, "bwrap: setting up uid map: Permission denied") == 0, "the failure carries bwrap's first line, got %s", error ? error : "(null)");
    g_free(error);
    native_sdk_sandbox_seams.bwrap = quiet;
    CHECK(native_sdk_sandbox_probe(&error) == 0 && error && strcmp(error, "bwrap exited with status 1") == 0, "a silent failure names the exit status, got %s", error ? error : "(null)");
    g_free(error);
    native_sdk_sandbox_seams.bwrap = NULL;
    g_free(ok);
    g_free(blocked);
    g_free(quiet);

    g_setenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS", "1", TRUE);
    CHECK(native_sdk_sandbox_not_bwrap(), "WebKit starts no bwrap when the user turned its sandbox off");
    g_setenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS", "0", TRUE);
    CHECK(!native_sdk_sandbox_not_bwrap() || g_file_test("/.flatpak-info", G_FILE_TEST_EXISTS) || g_file_test("/run/.containerenv", G_FILE_TEST_EXISTS), "\"0\" keeps WebKit's sandbox on");
    g_unsetenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS");
    g_setenv("SNAP", "/snap/x/1", TRUE);
    g_setenv("SNAP_NAME", "x", TRUE);
    g_setenv("SNAP_REVISION", "1", TRUE);
    CHECK(native_sdk_sandbox_not_bwrap(), "WebKit starts no bwrap inside a Snap");
    g_unsetenv("SNAP");
    g_unsetenv("SNAP_NAME");
    g_unsetenv("SNAP_REVISION");
}

/* The script pkexec runs as root, run here with its system paths pointed
 * at this test's directory and a stand-in install and apparmor_parser. */
static char *patched_install_script(const char *parser, const char *profile_dir) {
    char *from_parser = g_strdup("for candidate in /usr/sbin/apparmor_parser /sbin/apparmor_parser; do");
    char *to_parser = g_strdup_printf("for candidate in %s; do", parser);
    char *from_dir = g_strdup("dir=/etc/apparmor.d");
    char *to_dir = g_strdup_printf("dir=%s", profile_dir);
    GString *script = g_string_new(native_sdk_apparmor_install_script);
    CHECK(strstr(script->str, from_parser) && strstr(script->str, from_dir), "the root script finds apparmor_parser and the profile directory where the test expects");
    g_string_replace(script, from_parser, to_parser, 1);
    g_string_replace(script, from_dir, to_dir, 1);
    g_free(from_parser);
    g_free(to_parser);
    g_free(from_dir);
    g_free(to_dir);
    return g_string_free(script, FALSE);
}

static int run_install_script(const char *script, const char *name, const char *path) {
    char *bin = in_dir("bin");
    const char *old_path = g_getenv("PATH");
    char *search = g_strdup_printf("%s:%s", bin, old_path ? old_path : "/usr/bin:/bin");
    char **env = g_environ_setenv(g_get_environ(), "PATH", search, TRUE);
    env = g_environ_setenv(env, "TEST_DIR", dir, TRUE);
    char *argv[] = { (char *)"/bin/sh", (char *)"-c", (char *)script, (char *)"sh", (char *)name, (char *)path, NULL };
    int status = -1;
    g_spawn_sync(NULL, argv, env, G_SPAWN_STDERR_TO_DEV_NULL, NULL, NULL, NULL, NULL, &status, NULL);
    g_strfreev(env);
    g_free(search);
    g_free(bin);
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static void check_install_script(void) {
    char *parser = in_dir("parser");
    char *bin = in_dir("bin");
    char *profiles = in_dir("apparmor.d");
    g_mkdir_with_parents(bin, 0755);
    g_mkdir_with_parents(profiles, 0755);
    write_script("parser", "printf '%s\\n' \"$*\" >> \"$TEST_DIR/parser.log\"; [ \"$1\" != --skip-kernel-load ] || [ ! -e \"$TEST_DIR/parser.reject\" ]");
    write_script("bin/install", "shift 6; cp \"$1\" \"$2\"");
    char *script = patched_install_script(parser, profiles);
    const char *name = "native-sdk.dev.native-sdk.sandbox_test";
    const char *path = "/home/u/Apps/Sandbox Test-1.0 \xe6\xb5\x8b.AppImage";
    char *installed_path = g_build_filename(profiles, name, NULL);

    write_text("parser.log", "");
    CHECK(run_install_script(script, name, path) == 0, "the root script succeeds");
    char *installed = NULL;
    g_file_get_contents(installed_path, &installed, NULL, NULL);
    char *expected = native_sdk_apparmor_profile(name, path);
    CHECK(installed && expected && strcmp(installed, expected) == 0, "root installs the same profile the host shows:\n%s", installed ? installed : "(null)");
    char *log = read_text("parser.log");
    char *load = g_strdup_printf("\n--replace %s\n", installed_path);
    CHECK(log && g_str_has_prefix(log, "--skip-kernel-load --skip-cache ") && g_str_has_suffix(log, load) && count_lines("parser.log") == 2, "root checks its own copy, then loads the installed one:\n%s", log ? log : "(null)");
    g_free(load);
    g_free(log);
    g_free(installed);
    g_free(expected);

    const char *bad_names[] = { "other.x", "native-sdk.", "native-sdk.a b", "native-sdk.a/../b", "native-sdk.a\nb" };
    for (size_t i = 0; i < sizeof(bad_names) / sizeof(bad_names[0]); i++) {
        write_text("parser.log", "");
        CHECK(run_install_script(script, bad_names[i], path) == 64 && count_lines("parser.log") == 0, "root refuses the profile name %s", bad_names[i]);
    }
    const char *bad_paths[] = { "relative/App.AppImage", "/a/\"q\".AppImage", "/a/glob*.AppImage", "/a/b\\c", "/a/q?", "/a/[x]", "/a/{x}", "/a/^x", "/a/@{HOME}", "/a/new\nline", "/a/tab\tx" };
    for (size_t i = 0; i < sizeof(bad_paths) / sizeof(bad_paths[0]); i++) {
        write_text("parser.log", "");
        CHECK(run_install_script(script, name, bad_paths[i]) == 64 && count_lines("parser.log") == 0, "root refuses the path %s", bad_paths[i]);
    }

    g_unlink(installed_path);
    write_text("parser.reject", "");
    write_text("parser.log", "");
    CHECK(run_install_script(script, name, path) != 0, "a profile that does not parse fails the script");
    CHECK(!g_file_test(installed_path, G_FILE_TEST_EXISTS) && count_lines("parser.log") == 1, "and nothing is installed or loaded");
    char *reject = in_dir("parser.reject");
    g_unlink(reject);
    g_free(reject);

    g_free(script);
    g_free(installed_path);
    g_free(parser);
    g_free(bin);
    g_free(profiles);
}

/* A launch path that exists, inside an AppImage mount this executable is
 * in, so the explanation can offer the install. */
static char *appimage;

static void enter_appimage(void) {
    char *self = g_file_read_link("/proc/self/exe", NULL);
    char *self_dir = g_path_get_dirname(self);
    g_setenv("APPIMAGE", appimage, TRUE);
    g_setenv("APPDIR", self_dir, TRUE);
    g_free(self);
    g_free(self_dir);
}

static void check_blocked_host(void) {
    char *blocked = in_dir("bwrap-counted");
    char *sysctl = in_dir("sysctl-on");
    char *parser = in_dir("parser");
    char *pkexec = in_dir("pkexec");
    native_sdk_sandbox_seams.bwrap = blocked;
    native_sdk_sandbox_seams.sysctl = sysctl;
    native_sdk_sandbox_seams.apparmor_parser = parser;
    native_sdk_sandbox_seams.pkexec = pkexec;
    enter_appimage();
    write_text("probes.log", "");
    reset_seen();

    native_sdk_gtk_host_t *host = blocked_host();
    load_main(host);
    CHECK(host->windows[0].web_view == NULL, "a blocked sandbox creates no main WebView");
    CHECK(host->windows[0].has_blocked_load && host->windows[0].blocked_source && strcmp(host->windows[0].blocked_source, "<p>sandbox</p>") == 0, "the load is kept for a reload");
    CHECK(count_lines("probes.log") == 1, "the load ran bwrap once");
    CHECK(explained == 1, "the explanation came, got %d", explained);
    CHECK(explained_installable == 1, "it offers the install where AppArmor restricts user namespaces and pkexec and apparmor_parser exist");
    CHECK(explained_title && strcmp(explained_title, "\xe2\x80\x9cSandbox Test\xe2\x80\x9d can\xe2\x80\x99t show web content") == 0, "the title names the app, got %s", explained_title ? explained_title : "(null)");
    CHECK(explained_detail && strstr(explained_detail, "AppArmor") && strstr(explained_detail, appimage), "the detail names AppArmor and the AppImage, got %s", explained_detail ? explained_detail : "(null)");
    CHECK(host->web_sandbox_fix == NULL, "an install the user did not choose is released");
    CHECK(events == 0, "launch_failed waits for the next loop turn");
    drain_loop();
    CHECK(events == 1, "the load reported once, got %d", events);
    CHECK(last_event.window_id == 1 && strcmp(last_label, "main") == 0 && last_event.process_gone_reason == NATIVE_SDK_GTK_PROCESS_LAUNCH_FAILED, "for the window's main WebView, as launch_failed");

    load_main(host);
    drain_loop();
    CHECK(events == 2, "another load checks again and reports again, got %d", events);
    CHECK(count_lines("probes.log") == 2, "another load runs bwrap again");
    CHECK(explained == 1, "the explanation still came once");

    CHECK(native_sdk_gtk_reload_webview(host, 1, "main", 4) == 1, "a reload takes the kept load");
    drain_loop();
    CHECK(count_lines("probes.log") == 3 && events == 3, "the reload checks again and reports again (bwrap %d, events %d)", count_lines("probes.log"), events);
    CHECK(host->windows[0].has_blocked_load && host->windows[0].blocked_source && strcmp(host->windows[0].blocked_source, "<p>sandbox</p>") == 0, "a reload turned away keeps the load");

    CHECK(native_sdk_gtk_set_webview_frame(host, 1, "main", 4, 0, 0, 100, 100) == 0, "placing a main WebView that does not exist fails");
    CHECK(count_lines("probes.log") == 3, "placement does not run bwrap again");
    const char url[] = "https://example.com/";
    CHECK(native_sdk_gtk_create_webview(host, 1, "side", 4, url, sizeof(url) - 1, 0, 0, 100, 100, 0, 0, 0) == 0, "a child WebView cannot be created");
    CHECK(count_lines("probes.log") == 4, "creating a child WebView checks again");
    drain_loop();
    CHECK(events == 3, "a failed child creation reports nothing more");
    free_host(host);

    /* Allow, chosen in the explanation, runs the install for this app. */
    write_text("pkexec.status", "0");
    reset_seen();
    explain_choice = 1;
    host = blocked_host();
    load_main(host);
    CHECK(explained == 1 && explained_installable == 1, "the explanation offered the install");
    for (int i = 0; i < 500 && !relaunched; i++) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        g_usleep(10000);
    }
    char *args = read_text("pkexec.args");
    char *expected_args = g_strdup_printf("/bin/sh\n-c\n%s\nsh\nnative-sdk.dev.native-sdk.sandbox_test\n%s\n", native_sdk_apparmor_install_script, appimage);
    CHECK(args && strcmp(args, expected_args) == 0, "Allow runs the root script with the profile's name and the AppImage:\n%s", args ? args : "(null)");
    char *shell = read_text("pkexec.shell");
    CHECK(shell && strcmp(shell, "/bin/sh\n") == 0, "pkexec gets SHELL=/bin/sh, got %s", shell ? shell : "(null)");
    CHECK(relaunched && relaunched[3] && strcmp(relaunched[3], "sh") == 0 && relaunched[4] && strcmp(relaunched[4], appimage) == 0 && relaunched[5] == NULL, "after the install the app restarts from its AppImage");
    CHECK(host->web_sandbox_fix == NULL, "the install is released");
    g_free(args);
    g_free(expected_args);
    g_free(shell);
    free_host(host);

    /* No AppArmor restriction: something else blocks user namespaces. */
    char *sysctl_off = in_dir("sysctl-off");
    native_sdk_sandbox_seams.sysctl = sysctl_off;
    reset_seen();
    host = blocked_host();
    load_main(host);
    CHECK(explained == 1 && explained_installable == 0, "without the AppArmor restriction there is no install to offer");
    CHECK(explained_detail && strstr(explained_detail, "bwrap: setting up uid map: Permission denied") && !strstr(explained_detail, "AppArmor"), "the detail carries bwrap's message, got %s", explained_detail ? explained_detail : "(null)");
    free_host(host);
    g_free(sysctl_off);
    native_sdk_sandbox_seams.sysctl = sysctl;

    /* AppArmor, but no pkexec to ask with. */
    char *missing = in_dir("no-pkexec");
    native_sdk_sandbox_seams.pkexec = NULL;
    reset_seen();
    if (!g_file_test("/usr/bin/pkexec", G_FILE_TEST_EXISTS) && !g_file_test("/bin/pkexec", G_FILE_TEST_EXISTS)) {
        host = blocked_host();
        load_main(host);
        CHECK(explained == 1 && explained_installable == 0, "without pkexec the explanation says what to install instead");
        CHECK(explained_detail && strstr(explained_detail, "AppArmor") && strstr(explained_detail, "user namespaces"), "the detail names the profile to ask for, got %s", explained_detail ? explained_detail : "(null)");
        free_host(host);
    }
    g_free(missing);
    native_sdk_sandbox_seams.pkexec = pkexec;

    /* An AppImage path that does not exist (moved, or a deleted executable). */
    g_setenv("APPIMAGE", "/nonexistent/Sandbox Test.AppImage", TRUE);
    reset_seen();
    host = blocked_host();
    load_main(host);
    CHECK(explained == 1 && explained_installable == 0, "no install is offered for a launch path that does not exist");
    free_host(host);
    enter_appimage();

    /* A passed check holds for the process. */
    char *ok = in_dir("bwrap-ok");
    reset_seen();
    host = blocked_host();
    native_sdk_sandbox_seams.bwrap = ok;
    CHECK(native_sdk_web_sandbox_ready(host, NULL, 1) == 1, "a bwrap that works makes the host ready");
    native_sdk_sandbox_seams.bwrap = blocked;
    write_text("probes.log", "");
    CHECK(native_sdk_web_sandbox_ready(host, NULL, 1) == 1 && count_lines("probes.log") == 0, "and the host stays ready without running bwrap again");
    free_host(host);

    /* WebKit's sandbox turned off by the user: nothing to check. */
    reset_seen();
    host = blocked_host();
    g_setenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS", "1", TRUE);
    CHECK(native_sdk_web_sandbox_ready(host, NULL, 1) == 1 && count_lines("probes.log") == 0 && explained == 0, "a sandbox the user turned off is not checked");
    g_unsetenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS");
    free_host(host);
    g_free(ok);

    native_sdk_sandbox_seams.bwrap = NULL;
    native_sdk_sandbox_seams.sysctl = NULL;
    native_sdk_sandbox_seams.apparmor_parser = NULL;
    native_sdk_sandbox_seams.pkexec = NULL;
    g_unsetenv("APPIMAGE");
    g_unsetenv("APPDIR");
    g_free(blocked);
    g_free(sysctl);
    g_free(parser);
    g_free(pkexec);
}

static native_sdk_sandbox_fix_t *new_fix(native_sdk_gtk_host_t *host) {
    native_sdk_sandbox_fix_t *fix = g_new0(native_sdk_sandbox_fix_t, 1);
    fix->host = host;
    fix->profile_name = g_strdup("native-sdk.dev.native-sdk.sandbox_test");
    fix->launch_path = g_strdup(appimage);
    fix->pkexec = in_dir("pkexec");
    fix->error_fd = -1;
    host->web_sandbox_fix = fix;
    return fix;
}

static void settle_install(native_sdk_gtk_host_t *host) {
    for (int i = 0; i < 500 && host->web_sandbox_fix; i++) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        g_usleep(10000);
    }
}

static void check_install(void) {
    native_sdk_gtk_host_t *host = blocked_host();

    write_text("pkexec.status", "126");
    reset_seen();
    new_fix(host);
    native_sdk_sandbox_install(host->web_sandbox_fix);
    settle_install(host);
    CHECK(host->web_sandbox_fix == NULL && relaunched == NULL && install_failures == 0, "a dismissed prompt (126) neither restarts nor reports");

    write_text("pkexec.status", "127");
    reset_seen();
    new_fix(host);
    native_sdk_sandbox_install(host->web_sandbox_fix);
    settle_install(host);
    CHECK(install_failures == 1 && install_failed_code == 127 && relaunched == NULL, "127 (no agent, a refused password) is reported");
    CHECK(install_failed_message && strcmp(install_failed_message, "Error executing command as another user: Not authorized") == 0, "with pkexec's last line, got %s", install_failed_message ? install_failed_message : "(null)");

    write_text("pkexec.status", "64");
    reset_seen();
    new_fix(host);
    native_sdk_sandbox_install(host->web_sandbox_fix);
    settle_install(host);
    CHECK(install_failures == 1 && install_failed_code == 64 && relaunched == NULL, "a failed install script is reported and nothing restarts");

    /* The host shuts down, or goes away, while pkexec still runs. */
    write_text("pkexec.status", "0");
    reset_seen();
    new_fix(host);
    native_sdk_sandbox_install(host->web_sandbox_fix);
    host->did_shutdown = 1;
    settle_install(host);
    CHECK(relaunched == NULL && install_failures == 0, "an install that finishes after the shutdown does nothing");
    host->did_shutdown = 0;
    reset_seen();
    new_fix(host);
    native_sdk_sandbox_install(host->web_sandbox_fix);
    native_sdk_release_web_sandbox(host);
    for (int i = 0; i < 100; i++) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        g_usleep(10000);
    }
    CHECK(relaunched == NULL && install_failures == 0, "an install that finishes after the host is gone does nothing");
    free_host(host);
}

int main(void) {
    g_setenv("LANGUAGE", "C", TRUE);
    g_setenv("LC_ALL", "C", TRUE);
    dir = g_dir_make_tmp("native-sdk-sandbox-XXXXXX", NULL);
    if (!dir) {
        fprintf(stderr, "webview-sandbox-test: no temporary directory\n");
        return 1;
    }
    g_setenv("TEST_DIR", dir, TRUE);
    native_sdk_sandbox_seams.explain = on_explain;
    native_sdk_sandbox_seams.install_failed = on_install_failed;
    native_sdk_sandbox_seams.relaunch = on_relaunch;
    write_script("bwrap-ok", "exit 0");
    write_script("bwrap-blocked", "echo 'bwrap: setting up uid map: Permission denied' >&2\nexit 1");
    write_script("bwrap-quiet", "exit 1");
    write_script("bwrap-counted", "echo probe >> \"$TEST_DIR/probes.log\"\necho 'bwrap: setting up uid map: Permission denied' >&2\nexit 1");
    write_text("sysctl-on", "1\n");
    write_text("sysctl-off", "0\n");
    write_script("pkexec", "printf '%s\\n' \"$@\" > \"$TEST_DIR/pkexec.args\"; printf '%s\\n' \"$SHELL\" > \"$TEST_DIR/pkexec.shell\"; status=$(cat \"$TEST_DIR/pkexec.status\"); [ \"$status\" != 127 ] || echo 'Error executing command as another user: Not authorized' >&2; exit $status");
    appimage = in_dir("Sandbox Test.AppImage");
    write_text("Sandbox Test.AppImage", "");

    check_profiles();
    check_waiter();
    check_launch_path();
    check_probe();
    check_install_script();
    check_blocked_host();
    check_install();

    char *remove[] = { (char *)"rm", (char *)"-rf", dir, NULL };
    g_spawn_sync(NULL, remove, NULL, G_SPAWN_SEARCH_PATH, NULL, NULL, NULL, NULL, NULL, NULL);
    fprintf(stderr, "webview-sandbox-test: %d checks, %d failed\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
