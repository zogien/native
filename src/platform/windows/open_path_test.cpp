/* Opening paths with other apps against the production Windows host, with
 * nothing launched:
 *
 *  scheme       An unregistered URL scheme has no default app, and https
 *               answers either a ProgId or no app, never a failure.
 *  handlers     Executables, shortcuts and scripts count as associated;
 *               only the shell's Unknown fallback does not.
 *  missing      A path that does not exist is reported as missing, with or
 *               without an explicit class.
 *  unassociated A file whose extension nothing handles reports no handler
 *               instead of the shell's "How do you want to open this?"
 *               prompt.
 *  class        A class that is not registered reports no handler, even
 *               for a file that has an association.
 *  invalid      Empty paths and a missing app pointer are invalid calls.
 *
 * Opening that does launch an app (by association, and with the https
 * ProgId overriding a .html association) is a manual check: a CI runner
 * should not start browsers or editors. For it, run the harness as
 *
 *   windows-open-path-test --default <scheme>
 *   windows-open-path-test --open <path> [<app id>]
 *
 * which print the host's answer instead of running the steps. */
#include "webview2_host.cpp"

namespace {

const char *step = "scheme";

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", step, message);
    ExitProcess(1);
}

std::string tempFile(const wchar_t *name) {
    wchar_t dir[MAX_PATH];
    require(GetTempPathW(MAX_PATH, dir) > 0, "the temp directory");
    std::wstring path = std::wstring(dir) + name;
    HANDLE file = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    require(file != INVALID_HANDLE_VALUE, "a temp file");
    CloseHandle(file);
    return narrow(path);
}

int openPath(const std::string &path, const char *app) {
    return native_sdk_windows_open_path(nullptr, path.data(), path.size(), app, app ? strlen(app) : 0);
}

}  // namespace

int main(int argc, char **argv) {
    require(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE)), "COM on this thread");

    if (argc == 3 && strcmp(argv[1], "--default") == 0) {
        char found[1024];
        size_t found_len = 0;
        const int result = native_sdk_windows_default_app(nullptr, argv[2], strlen(argv[2]), found, sizeof(found), &found_len);
        printf("default %s: %d %.*s\n", argv[2], result, static_cast<int>(found_len), found);
        return 0;
    }
    if ((argc == 3 || argc == 4) && strcmp(argv[1], "--open") == 0) {
        printf("open %s: %d\n", argv[2], openPath(argv[2], argc == 4 ? argv[3] : nullptr));
        return 0;
    }

    char id[1024];
    size_t id_len = 1;
    const char unregistered[] = "native-sdk-unregistered-scheme";
    require(native_sdk_windows_default_app(nullptr, unregistered, sizeof(unregistered) - 1, id, sizeof(id), &id_len) == -1, "an unregistered scheme has no default app");
    require(id_len == 0, "no id is written for a missing app");
    const int https = native_sdk_windows_default_app(nullptr, "https", 5, id, sizeof(id), &id_len);
    require(https == 1 || https == -1, "https answers an app or none");
    require(https != 1 || (id_len > 0 && id_len < sizeof(id)), "a found ProgId is not empty");

    // Everything a double-click opens has a handler, executables and
    // shortcuts included; only the Unknown fallback does not count.
    step = "handlers";
    require(shellHasApplication(L".txt"), ".txt has a handler");
    require(shellHasApplication(L".exe"), ".exe has a handler");
    require(shellHasApplication(L".lnk"), ".lnk has a handler");
    require(shellHasApplication(L".bat"), ".bat has a handler");
    require(shellHasApplication(L"txtfile"), "a registered class has a handler");
    require(!shellHasApplication(L".native-sdk-unassociated"), "an unassociated extension has none");
    require(!shellHasApplication(L""), "a file name without an extension has none");
    require(!shellHasApplication(L"NativeSdk.OpenPathTest.Unregistered"), "an unregistered class has none");
    require(fileExtension(L"C:\\reports\\report.html") == L".html", "the extension of the file name");
    require(fileExtension(L"C:\\reports.v2\\report").empty(), "a dot in a folder name is no extension");

    step = "missing";
    const std::string missing = "C:\\native-sdk-open-path-test\\missing.html";
    require(openPath(missing, nullptr) == -1, "a missing path by association");
    require(openPath(missing, "txtfile") == -1, "a missing path with a class");

    step = "unassociated";
    const std::string unassociated = tempFile(L"native-sdk-open-path-test.native-sdk-unassociated");
    require(openPath(unassociated, nullptr) == -2, "no handler for an unassociated extension");

    step = "class";
    const std::string text = tempFile(L"native-sdk-open-path-test.txt");
    require(openPath(text, "NativeSdk.OpenPathTest.Unregistered") == -2, "an unregistered class has no handler");

    step = "invalid";
    require(native_sdk_windows_open_path(nullptr, nullptr, 0, nullptr, 0) == 0, "no path");
    require(native_sdk_windows_open_path(nullptr, text.data(), text.size(), nullptr, 4) == 0, "an app length without an app");
    require(native_sdk_windows_default_app(nullptr, "https", 5, nullptr, 0, &id_len) == 0, "no buffer");

    DeleteFileW(widen(unassociated).c_str());
    DeleteFileW(widen(text).c_str());
    CoUninitialize();
    fprintf(stderr, "open-path-test: all steps passed\n");
    return 0;
}
