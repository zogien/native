const authorization = @import("authorization_policy.zig");
const std = @import("std");
const credential_status = @import("../platform/credential_status.zig");
const credentials_store = @import("credentials_store.zig");
const json = @import("json");
const validation = @import("validation.zig");
const admission = @import("system_admission_policy.zig");
const command_policy = @import("command_policy.zig");
const status_validation = @import("status_validation.zig");
const bridge_payload = @import("bridge_payload.zig");
const bridge_descriptors = @import("bridge_descriptor_policy.zig");
const bridge_responses = @import("bridge_responses.zig");
const bridge = @import("../bridge/root.zig");
const platform = @import("../platform/root.zig");
const security = @import("../security/root.zig");
const RuntimeTrayItems = @import("state.zig").RuntimeTrayItems;

const jsonStringField = bridge_payload.jsonStringField;
const jsonBoolField = bridge_payload.jsonBoolField;
const platformFeatureFromString = bridge_descriptors.platformFeatureFromString;
const writeBoolJson = bridge_responses.writeBoolJson;
const writeTrueJson = bridge_responses.writeTrueJson;

const validateCredential = validation.validateCredential;
const validateCredentialKey = validation.validateCredentialKey;
const validateTrayMenuItems = validation.validateTrayMenuItems;
const validateTrayOptions = validation.validateTrayOptions;
const validateTrayShell = validation.validateTrayShell;
const validateTrayTitle = validation.validateTrayTitle;

fn optionalNotificationString(payload: []const u8, field: []const u8, storage: *json.StringStorage) ![]const u8 {
    if (json.fieldValue(payload, field) == null) return "";
    return jsonStringField(payload, field, storage) orelse error.InvalidNotificationOptions;
}

pub fn RuntimeSystemServices(comptime Runtime: type) type {
    return struct {
        pub fn readClipboard(self: *Runtime, buffer: []u8) anyerror![]const u8 {
            return self.readClipboardData("text/plain", buffer);
        }

        pub fn writeClipboard(self: *Runtime, text: []const u8) anyerror!void {
            try self.writeClipboardData(.{ .mime_type = "text/plain", .bytes = text });
        }

        pub fn readClipboardData(self: *Runtime, mime_type: []const u8, buffer: []u8) anyerror![]const u8 {
            try admission.mime(self.system_admission_policy, mime_type);
            return self.options.platform.services.readClipboardData(mime_type, buffer);
        }

        pub fn writeClipboardData(self: *Runtime, data: platform.ClipboardData) anyerror!void {
            try admission.clipboard(self.system_admission_policy, data);
            try self.options.platform.services.writeClipboardData(data);
        }

        pub fn openExternalUrl(self: *Runtime, url: []const u8) anyerror!void {
            try validateExternalUrl(self, url);
            try self.options.platform.services.openExternalUrl(url);
        }

        pub fn revealPath(self: *Runtime, path: []const u8) anyerror!void {
            try admission.reveal(self.system_admission_policy, path);
            try self.options.platform.services.revealPath(path);
        }

        /// Open a local file or folder with the application the OS
        /// associates with it, or with `app` (an id from `defaultApp`).
        /// Opening by association runs executables, so this requires the
        /// `filesystem` permission.
        pub fn openPath(self: *Runtime, path: []const u8, app: ?[]const u8) anyerror!void {
            try validation.validateOpenPath(path);
            if (app) |id| try validation.validateAppId(id);
            if (self.options.platform.services.open_path_fn == null) return error.UnsupportedService;
            if (!authorization.hasPermission(self.authorization_policy, self.options.security.permissions, security.permission_filesystem)) {
                return error.PermissionDenied;
            }
            try self.options.platform.services.openPath(path, app);
        }

        /// The app id of the application the OS uses for URLs with
        /// `scheme`; for `https`, the default browser. Reading it needs no
        /// permission: it names an application, not user data.
        pub fn defaultApp(self: *Runtime, scheme: []const u8, buffer: []u8) anyerror![]const u8 {
            try validation.validateUrlScheme(scheme);
            const id = try self.options.platform.services.defaultApp(scheme, buffer);
            if (id.len == 0 or id.len > buffer.len) return error.NoApplication;
            return id;
        }

        /// The engine behind this app's WebViews and its version, written
        /// into `buffer` (`platform.max_web_engine_version_bytes` is
        /// enough). A build without the web layer answers `.none` without
        /// asking the host, so a canvas app never touches an engine.
        /// Reading it never starts the engine; see
        /// `PlatformServices.web_engine_info_fn` for each host's format.
        /// Errors: `error.UnsupportedService` on a host that cannot tell.
        pub fn webEngine(self: *Runtime, buffer: []u8) anyerror!platform.WebEngineInfo {
            if (!self.options.web_layer) return .{};
            const info = try self.options.platform.services.webEngineInfo(buffer);
            if (info.name == .none) return .{};
            return info;
        }

        /// `{"engine":"webview2","version":"143.0.3650.80"}` for the bridge.
        pub fn webEngineJson(self: *Runtime, output: []u8) ![]const u8 {
            var version_buffer: [platform.max_web_engine_version_bytes]u8 = undefined;
            const info = try self.webEngine(&version_buffer);
            var writer = std.Io.Writer.fixed(output);
            try writer.writeAll("{\"engine\":");
            try json.writeString(&writer, @tagName(info.name));
            try writer.writeAll(",\"version\":");
            try json.writeString(&writer, info.version);
            try writer.writeByte('}');
            return writer.buffered();
        }

        pub fn addRecentDocument(self: *Runtime, path: []const u8) anyerror!void {
            try admission.recent(self.system_admission_policy, path);
            try self.options.platform.services.addRecentDocument(path);
        }

        pub fn clearRecentDocuments(self: *Runtime) anyerror!void {
            try self.options.platform.services.clearRecentDocuments();
        }

        pub fn showOpenDialog(self: *Runtime, options: platform.OpenDialogOptions, buffer: []u8) anyerror!platform.OpenDialogResult {
            try admission.open(self.system_admission_policy, options, buffer);
            return self.options.platform.services.showOpenDialog(options, buffer);
        }

        pub fn showSaveDialog(self: *Runtime, options: platform.SaveDialogOptions, buffer: []u8) anyerror!?[]const u8 {
            try admission.save(self.system_admission_policy, options, buffer);
            return self.options.platform.services.showSaveDialog(options, buffer);
        }

        pub fn showMessageDialog(self: *Runtime, options: platform.MessageDialogOptions) anyerror!platform.MessageDialogResult {
            try admission.message(self.system_admission_policy, options);
            return self.options.platform.services.showMessageDialog(options);
        }

        pub fn showNotification(self: *Runtime, options: platform.NotificationOptions) anyerror!void {
            try admission.notification(self.system_admission_policy, options);
            try self.options.platform.services.showNotification(options);
        }

        pub fn setCredential(self: *Runtime, credential: platform.Credential) anyerror!void {
            credential_status.last = null;
            try validateCredential(credential);
            const execution = credentials_store.execute(.{
                .services = &self.options.platform.services,
                .service = credential.service,
                .permitted = true,
            }, .set, credential.account, credential.secret, &.{});
            try credentialOutcome(execution.outcome);
        }

        pub fn getCredential(self: *Runtime, key: platform.CredentialKey, buffer: []u8) anyerror!?[]const u8 {
            credential_status.last = null;
            try validateCredentialKey(key);
            const execution = credentials_store.execute(.{
                .services = &self.options.platform.services,
                .service = key.service,
                .permitted = true,
            }, .get, key.account, "", buffer);
            if (execution.outcome == .miss) return null;
            try credentialOutcome(execution.outcome);
            return buffer[0..execution.len];
        }

        pub fn deleteCredential(self: *Runtime, key: platform.CredentialKey) anyerror!bool {
            credential_status.last = null;
            try validateCredentialKey(key);
            const execution = credentials_store.execute(.{
                .services = &self.options.platform.services,
                .service = key.service,
                .permitted = true,
            }, .delete, key.account, "", &.{});
            if (execution.outcome == .miss) return false;
            try credentialOutcome(execution.outcome);
            return true;
        }

        fn credentialOutcome(outcome: credentials_store.Outcome) anyerror!void {
            return switch (outcome) {
                .ok => {},
                .miss => error.CredentialNotFound,
                .locked => error.UnsupportedService,
                .denied => error.PermissionDenied,
                .over_bound => error.CredentialFieldTooLarge,
                .io_failed, .rejected => error.CredentialStoreFailed,
            };
        }

        pub fn formatLocalTime(self: *Runtime, timestamp_ms: i64, style: platform.LocalTimeStyle, buffer: []u8) anyerror![]const u8 {
            return self.options.platform.services.formatLocalTime(timestamp_ms, style, buffer);
        }

        /// Post a key chord to the focused app; requires the `keyboard_input` manifest permission.
        pub fn sendKeyChord(self: *Runtime, chord: platform.KeyChord) anyerror!void {
            try requireKeyboardInput(self);
            try self.options.platform.services.sendKeyChord(chord);
        }

        /// Report the OS grant for synthesized input; `prompt` asks the OS to show its grant prompt.
        pub fn keyboardInputAccess(self: *Runtime, prompt: bool) anyerror!platform.KeyboardInputAccess {
            try requireKeyboardInput(self);
            return self.options.platform.services.keyboardInputAccess(prompt);
        }

        fn requireKeyboardInput(self: *Runtime) error{ UnsupportedService, PermissionDenied }!void {
            if (self.options.platform.services.send_key_chord_fn == null) return error.UnsupportedService;
            if (!authorization.hasPermission(self.authorization_policy, self.options.security.permissions, security.permission_keyboard_input)) {
                return error.PermissionDenied;
            }
        }

        pub fn createStatusItem(self: *Runtime, status_item_id: platform.StatusItemId, options: platform.TrayOptions) anyerror!void {
            if (self.command_policy) |policy| try status_validation.identity(policy, status_item_id) else try validation.validateStatusItemId(status_item_id);
            if (self.command_policy) |policy| try status_validation.options(policy, options) else try validateTrayOptions(options);
            const status_item = try statusItemSlot(self, status_item_id);
            const was_active = status_item.active;
            // A new status item's menu storage is allocated before the
            // platform sees the item, so a refusal leaves nothing created.
            const allocated_items = status_item.items == null;
            if (allocated_items) status_item.items = try self.owned_allocator.create(RuntimeTrayItems);
            errdefer if (allocated_items) {
                self.owned_allocator.destroy(status_item.items.?);
                status_item.items = null;
                status_item.item_count = 0;
            };
            try self.options.platform.services.createStatusItem(status_item_id, options);
            try storeTrayItems(status_item, options.items);
            const title = if (options.presentation.title.len > 0) options.presentation.title else options.title;
            status_item.title = try copyInto(&status_item.title_storage, title);
            status_item.id = status_item_id;
            status_item.active = true;
            status_item.visible = options.visible;
            if (!was_active) self.status_item_count += 1;
        }

        pub fn createTray(self: *Runtime, options: platform.TrayOptions) anyerror!void {
            return self.createStatusItem(platform.primary_status_item_id, options);
        }

        pub fn updateStatusItemShell(self: *Runtime, status_item_id: platform.StatusItemId, shell: platform.TrayShell) anyerror!void {
            if (self.command_policy) |policy| try status_validation.identity(policy, status_item_id) else try validation.validateStatusItemId(status_item_id);
            if (self.command_policy) |policy| try status_validation.shell(policy, shell) else try validateTrayShell(shell);
            const status_item = findStatusItem(self, status_item_id) orelse return error.InvalidTrayOptions;
            try self.options.platform.services.updateStatusItemShell(status_item_id, shell);
            status_item.visible = shell.visible;
        }

        pub fn updateStatusItemMenu(self: *Runtime, status_item_id: platform.StatusItemId, items: []const platform.TrayMenuItem) anyerror!void {
            if (self.command_policy) |policy| try status_validation.identity(policy, status_item_id) else try validation.validateStatusItemId(status_item_id);
            if (self.command_policy) |policy| try status_validation.menu(policy, items) else try validateTrayMenuItems(items);
            const status_item = findStatusItem(self, status_item_id) orelse return error.InvalidTrayOptions;
            try self.options.platform.services.updateStatusItemMenu(status_item_id, items);
            try storeTrayItems(status_item, items);
        }

        pub fn updateTrayMenu(self: *Runtime, items: []const platform.TrayMenuItem) anyerror!void {
            return self.updateStatusItemMenu(platform.primary_status_item_id, items);
        }

        /// Retitle the live status-bar button without re-creating the
        /// status item (a model-driven badge like "3 open" in the menu
        /// bar rides this seam). Platforms without the
        /// title seam report `UnsupportedService`; the menu keeps working.
        pub fn updateStatusItemTitle(self: *Runtime, status_item_id: platform.StatusItemId, title: []const u8) anyerror!void {
            if (self.command_policy) |policy| try status_validation.identity(policy, status_item_id) else try validation.validateStatusItemId(status_item_id);
            if (self.command_policy) |policy| try status_validation.title(policy, title) else try validateTrayTitle(title);
            const status_item = findStatusItem(self, status_item_id) orelse return error.InvalidTrayOptions;
            try self.options.platform.services.updateStatusItemTitle(status_item_id, title);
            status_item.title = try copyInto(&status_item.title_storage, title);
        }

        pub fn updateTrayTitle(self: *Runtime, title: []const u8) anyerror!void {
            return self.updateStatusItemTitle(platform.primary_status_item_id, title);
        }

        pub fn updateStatusItemPresentation(self: *Runtime, status_item_id: platform.StatusItemId, presentation: platform.TrayPresentation) anyerror!void {
            if (self.command_policy) |policy| try status_validation.identity(policy, status_item_id) else try validation.validateStatusItemId(status_item_id);
            if (self.command_policy) |policy| try status_validation.presentation(policy, presentation) else try validation.validateTrayPresentation(presentation);
            const status_item = findStatusItem(self, status_item_id) orelse return error.InvalidTrayOptions;
            try self.options.platform.services.updateStatusItemPresentation(status_item_id, presentation);
            status_item.title = try copyInto(&status_item.title_storage, presentation.title);
        }

        pub fn updateTrayPresentation(self: *Runtime, presentation: platform.TrayPresentation) anyerror!void {
            return self.updateStatusItemPresentation(platform.primary_status_item_id, presentation);
        }

        pub fn removeStatusItem(self: *Runtime, status_item_id: platform.StatusItemId) anyerror!void {
            if (self.command_policy) |policy| try status_validation.identity(policy, status_item_id) else try validation.validateStatusItemId(status_item_id);
            const status_item = findStatusItem(self, status_item_id) orelse return;
            try self.options.platform.services.removeStatusItem(status_item_id);
            if (status_item.items) |items| self.owned_allocator.destroy(items);
            status_item.* = .{};
            self.status_item_count -= 1;
        }

        pub fn removeTray(self: *Runtime) anyerror!void {
            return self.removeStatusItem(platform.primary_status_item_id);
        }

        pub fn statusItemExists(self: *const Runtime, status_item_id: platform.StatusItemId) bool {
            return findStatusItemConst(self, status_item_id) != null;
        }

        pub fn statusItemMenuItemExists(self: *const Runtime, status_item_id: platform.StatusItemId, item_id: platform.TrayItemId) bool {
            const status_item = findStatusItemConst(self, status_item_id) orelse return false;
            if (self.command_policy) |policy| return command_policy.menu(policy, status_item.trayItems(), item_id).exists;
            for (status_item.trayItems()) |item| {
                if (item.id == item_id) return true;
                if (item.segmented) |segmented| {
                    for (segmented.options) |option| if (option.id == item_id) return true;
                }
            }
            return false;
        }

        /// Whether automation may invoke this row exactly as a user can.
        /// Disabled native menu items and segmented choices cannot emit a
        /// platform action, so the automation seam must reject them too.
        pub fn statusItemMenuItemActionable(self: *const Runtime, status_item_id: platform.StatusItemId, item_id: platform.TrayItemId) bool {
            const status_item = findStatusItemConst(self, status_item_id) orelse return false;
            if (self.command_policy) |policy| return command_policy.menu(policy, status_item.trayItems(), item_id).actionable;
            for (status_item.trayItems()) |item| {
                if (item.id == item_id) return !item.separator and item.enabled and (item.role == .command or item.role == .agent);
                if (item.segmented) |segmented| {
                    for (segmented.options) |option| {
                        if (option.id == item_id) return option.enabled;
                    }
                }
            }
            return false;
        }

        pub fn trayItemExists(self: *const Runtime, item_id: platform.TrayItemId) bool {
            return self.statusItemMenuItemExists(platform.primary_status_item_id, item_id);
        }

        pub fn statusItemCommandNameForItem(self: *const Runtime, status_item_id: platform.StatusItemId, item_id: platform.TrayItemId) []const u8 {
            const status_item = findStatusItemConst(self, status_item_id) orelse return "tray.action";
            if (self.command_policy) |policy| {
                const selection = command_policy.menu(policy, status_item.trayItems(), item_id);
                const row = selection.row orelse return "tray.action";
                return if (selection.option) |option| status_item.trayItems()[row].segmented.?.options[option].command else status_item.trayItems()[row].command;
            }
            for (status_item.trayItems()) |item| {
                if (item.id == item_id and item.command.len > 0) return item.command;
                if (item.segmented) |segmented| {
                    for (segmented.options) |option| {
                        if (option.id == item_id) return option.command;
                    }
                }
            }
            return "tray.action";
        }

        pub fn trayCommandNameForItem(self: *const Runtime, item_id: platform.TrayItemId) []const u8 {
            return self.statusItemCommandNameForItem(platform.primary_status_item_id, item_id);
        }

        pub fn supportsFeatureFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            var scratch: [64]u8 = undefined;
            var storage = json.StringStorage.init(&scratch);
            const feature_name = jsonStringField(payload, "feature", &storage) orelse jsonStringField(payload, "name", &storage) orelse return error.InvalidPlatformFeature;
            const feature = platformFeatureFromString(self.bridge_descriptor_policy, feature_name) orelse return error.InvalidPlatformFeature;
            return writeBoolJson(self.supports(feature), output);
        }

        pub fn readClipboardTextFromJson(self: *Runtime, output: []u8) ![]const u8 {
            var value_buffer: [bridge.max_result_bytes]u8 = undefined;
            const value = try self.readClipboard(&value_buffer);
            var writer = std.Io.Writer.fixed(output);
            try json.writeString(&writer, value);
            return writer.buffered();
        }

        pub fn writeClipboardTextFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            var storage = json.StringStorage.init(output);
            const text = jsonStringField(payload, "text", &storage) orelse jsonStringField(payload, "data", &storage) orelse jsonStringField(payload, "value", &storage) orelse return error.InvalidClipboardOptions;
            try self.writeClipboard(text);
            return writeTrueJson(output);
        }

        pub fn readClipboardDataFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            var mime_storage_buffer: [platform.max_clipboard_mime_type_bytes]u8 = undefined;
            var storage = json.StringStorage.init(&mime_storage_buffer);
            const mime_type = jsonStringField(payload, "mimeType", &storage) orelse jsonStringField(payload, "type", &storage) orelse "text/plain";
            var value_buffer: [bridge.max_result_bytes]u8 = undefined;
            const value = try self.readClipboardData(mime_type, &value_buffer);
            var writer = std.Io.Writer.fixed(output);
            try writer.writeAll("{\"mimeType\":");
            try json.writeString(&writer, mime_type);
            try writer.writeAll(",\"data\":");
            try json.writeString(&writer, value);
            try writer.writeByte('}');
            return writer.buffered();
        }

        pub fn writeClipboardDataFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            var storage = json.StringStorage.init(output);
            const mime_type = jsonStringField(payload, "mimeType", &storage) orelse jsonStringField(payload, "type", &storage) orelse "text/plain";
            const data = jsonStringField(payload, "data", &storage) orelse jsonStringField(payload, "text", &storage) orelse jsonStringField(payload, "value", &storage) orelse return error.InvalidClipboardOptions;
            try self.writeClipboardData(.{ .mime_type = mime_type, .bytes = data });
            return writeTrueJson(output);
        }

        pub fn setCredentialFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            credential_status.last = null;
            var storage = json.StringStorage.init(output);
            const service = jsonStringField(payload, "service", &storage) orelse return error.InvalidCredentialOptions;
            const account = jsonStringField(payload, "account", &storage) orelse return error.InvalidCredentialOptions;
            const secret = jsonStringField(payload, "secret", &storage) orelse jsonStringField(payload, "value", &storage) orelse return error.InvalidCredentialOptions;
            try self.setCredential(.{ .service = service, .account = account, .secret = secret });
            return writeTrueJson(output);
        }

        pub fn getCredentialFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            credential_status.last = null;
            var storage = json.StringStorage.init(output);
            const service = jsonStringField(payload, "service", &storage) orelse return error.InvalidCredentialOptions;
            const account = jsonStringField(payload, "account", &storage) orelse return error.InvalidCredentialOptions;
            var secret_buffer: [platform.max_credential_secret_bytes]u8 = undefined;
            const secret = try self.getCredential(.{ .service = service, .account = account }, &secret_buffer);
            var writer = std.Io.Writer.fixed(output);
            if (secret) |value| {
                try json.writeString(&writer, value);
            } else {
                try writer.writeAll("null");
            }
            return writer.buffered();
        }

        pub fn deleteCredentialFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            credential_status.last = null;
            var storage = json.StringStorage.init(output);
            const service = jsonStringField(payload, "service", &storage) orelse return error.InvalidCredentialOptions;
            const account = jsonStringField(payload, "account", &storage) orelse return error.InvalidCredentialOptions;
            var writer = std.Io.Writer.fixed(output);
            try writer.writeAll(if (try self.deleteCredential(.{ .service = service, .account = account })) "true" else "false");
            return writer.buffered();
        }

        pub fn showNotificationFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            var storage = json.StringStorage.init(output);
            const title = jsonStringField(payload, "title", &storage) orelse return error.InvalidNotificationOptions;
            const subtitle = try optionalNotificationString(payload, "subtitle", &storage);
            const body = if (json.fieldValue(payload, "body") != null)
                try optionalNotificationString(payload, "body", &storage)
            else
                try optionalNotificationString(payload, "message", &storage);
            const notification_id = try optionalNotificationString(payload, "id", &storage);
            const action_label = try optionalNotificationString(payload, "actionLabel", &storage);
            const action_command = try optionalNotificationString(payload, "actionCommand", &storage);
            const activation_command = try optionalNotificationString(payload, "activationCommand", &storage);
            try self.showNotification(.{
                .id = notification_id,
                .title = title,
                .subtitle = subtitle,
                .body = body,
                .action_label = action_label,
                .action_command = action_command,
                .activation_command = activation_command,
            });
            return writeTrueJson(output);
        }

        pub fn openExternalUrlFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            var storage = json.StringStorage.init(output);
            const url = jsonStringField(payload, "url", &storage) orelse return error.InvalidExternalUrl;
            try self.openExternalUrl(url);
            return writeTrueJson(output);
        }

        pub fn revealPathFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            var storage = json.StringStorage.init(output);
            const path = jsonStringField(payload, "path", &storage) orelse return error.InvalidRevealPath;
            try self.revealPath(path);
            return writeTrueJson(output);
        }

        pub fn addRecentDocumentFromJson(self: *Runtime, payload: []const u8, output: []u8) ![]const u8 {
            var storage = json.StringStorage.init(output);
            const path = jsonStringField(payload, "path", &storage) orelse return error.InvalidRecentDocumentPath;
            try self.addRecentDocument(path);
            return writeTrueJson(output);
        }

        pub fn clearRecentDocumentsFromJson(self: *Runtime, output: []u8) ![]const u8 {
            try self.clearRecentDocuments();
            return writeTrueJson(output);
        }

        /// Read a `native-sdk.dialog.*` bridge payload. Strings land in
        /// `storage` and borrow it.
        pub fn dialogOptionsFromJson(kind: platform.DialogKind, payload: []const u8, storage: *json.StringStorage) !platform.DialogOptions {
            switch (kind) {
                .open => return .{ .open = .{
                    .title = jsonStringField(payload, "title", storage) orelse "",
                    .default_path = jsonStringField(payload, "defaultPath", storage) orelse "",
                    .allow_directories = jsonBoolField(payload, "allowDirectories") orelse false,
                    .allow_multiple = jsonBoolField(payload, "allowMultiple") orelse false,
                } },
                .save => return .{ .save = .{
                    .title = jsonStringField(payload, "title", storage) orelse "",
                    .default_path = jsonStringField(payload, "defaultPath", storage) orelse "",
                    .default_name = jsonStringField(payload, "defaultName", storage) orelse "",
                } },
                .message => {
                    const title = jsonStringField(payload, "title", storage) orelse "";
                    const message = jsonStringField(payload, "message", storage) orelse "";
                    const informative = jsonStringField(payload, "informativeText", storage) orelse "";
                    const primary = jsonStringField(payload, "primaryButton", storage) orelse "OK";
                    const secondary = jsonStringField(payload, "secondaryButton", storage) orelse "";
                    const tertiary = jsonStringField(payload, "tertiaryButton", storage) orelse "";
                    const style_str = jsonStringField(payload, "style", storage) orelse "info";
                    const style: platform.MessageDialogStyle = if (std.mem.eql(u8, style_str, "warning"))
                        .warning
                    else if (std.mem.eql(u8, style_str, "critical"))
                        .critical
                    else
                        .info;
                    const options: platform.MessageDialogOptions = .{
                        .style = style,
                        .title = title,
                        .message = message,
                        .informative_text = informative,
                        .primary_button = primary,
                        .secondary_button = secondary,
                        .tertiary_button = tertiary,
                        .cancel_role = if (json.fieldValue(payload, "cancelRole")) |value| role: {
                            const name = json.parseStringValue(value, storage) catch return error.InvalidDialogOptions;
                            break :role std.meta.stringToEnum(platform.MessageDialogResult, name) orelse return error.InvalidDialogOptions;
                        } else null,
                    };
                    try validation.validateMessageCancelRole(options);
                    return .{ .message = options };
                },
            }
        }

        /// The bridge result for a finished dialog: open dialogs answer an
        /// array of paths, save dialogs a path, message dialogs the
        /// pressed button's name. A dialog closed without a choice answers
        /// `null` (open, save) or `"dismissed"` (message).
        pub fn writeDialogResultJson(kind: platform.DialogKind, result: platform.DialogResult, output: []u8) ![]const u8 {
            var writer = std.Io.Writer.fixed(output);
            const chosen = result.outcome == .selected;
            switch (kind) {
                .open => {
                    if (!chosen or result.count == 0) {
                        try writer.writeAll("null");
                        return writer.buffered();
                    }
                    try writer.writeByte('[');
                    var paths = std.mem.splitScalar(u8, result.paths, '\n');
                    var first = true;
                    while (paths.next()) |path| {
                        if (path.len == 0) continue;
                        if (!first) try writer.writeByte(',');
                        first = false;
                        try json.writeString(&writer, path);
                    }
                    try writer.writeByte(']');
                },
                .save => if (chosen and result.paths.len > 0) try json.writeString(&writer, result.paths) else try writer.writeAll("null"),
                .message => try json.writeString(&writer, if (chosen) @tagName(result.button) else "dismissed"),
            }
            return writer.buffered();
        }
    };
}

fn storeTrayItems(status_item: anytype, items: []const platform.TrayMenuItem) !void {
    // Callers allocate the menu storage before the platform sees the item.
    const rows = status_item.items.?;
    status_item.item_count = 0;
    for (items, 0..) |item, index| {
        rows[index].id = item.id;
        rows[index].command = try copyInto(&rows[index].command_storage, item.command);
        rows[index].label = try copyInto(&rows[index].label_storage, item.label);
        rows[index].detail = try copyInto(&rows[index].detail_storage, item.detail);
        rows[index].separator = item.separator;
        rows[index].enabled = item.enabled;
        rows[index].role = item.role;
        rows[index].key = try copyInto(&rows[index].key_storage, item.key);
        rows[index].modifiers = item.modifiers;
        rows[index].segmented = null;
        rows[index].segment_option_count = 0;
        if (item.segmented) |segmented| {
            for (segmented.options, 0..) |option, option_index| {
                const stored = &rows[index].segment_options[option_index];
                stored.id = option.id;
                stored.label = try copyInto(&rows[index].segment_option_label_storage[option_index], option.label);
                stored.command = try copyInto(&rows[index].segment_option_command_storage[option_index], option.command);
                stored.selected = option.selected;
                stored.enabled = option.enabled;
            }
            rows[index].segment_option_count = segmented.options.len;
            const stored = &rows[index];
            stored.segmented = .{ .options = stored.segment_options[0..stored.segment_option_count] };
        }
        rows[index].metric = null;
        if (item.metric) |metric| {
            rows[index].metric = .{
                .primary_text = try copyInto(&rows[index].metric_primary_storage, metric.primary_text),
                .secondary_text = try copyInto(&rows[index].metric_secondary_storage, metric.secondary_text),
                .accessibility_label = try copyInto(&rows[index].metric_accessibility_storage, metric.accessibility_label),
            };
        }
        rows[index].chart = null;
        if (item.chart) |chart| {
            @memcpy(rows[index].chart_values[0..chart.values.len], chart.values);
            const leading_caption = try copyInto(&rows[index].chart_leading_caption_storage, chart.leading_caption);
            const trailing_summary = try copyInto(&rows[index].chart_trailing_summary_storage, chart.trailing_summary);
            const accessibility_label = try copyInto(&rows[index].chart_accessibility_label_storage, chart.accessibility_label);
            rows[index].chart = .{
                .values = rows[index].chart_values[0..chart.values.len],
                .min_value = chart.min_value,
                .max_value = chart.max_value,
                .leading_caption = leading_caption,
                .trailing_summary = trailing_summary,
                .accessibility_label = accessibility_label,
            };
        }
    }
    status_item.item_count = items.len;
}

fn findStatusItem(self: anytype, status_item_id: platform.StatusItemId) ?@TypeOf(&self.status_items[0]) {
    if (self.command_policy) |policy| {
        const selection = command_policy.slot(policy, &self.status_items, status_item_id, false, self.status_item_count);
        return if (selection.index) |index| &self.status_items[index] else null;
    }
    for (&self.status_items) |*status_item| {
        if (status_item.active and status_item.id == status_item_id) return status_item;
    }
    return null;
}

fn findStatusItemConst(self: anytype, status_item_id: platform.StatusItemId) ?@TypeOf(&self.status_items[0]) {
    if (self.command_policy) |policy| {
        const selection = command_policy.slot(policy, &self.status_items, status_item_id, false, self.status_item_count);
        return if (selection.index) |index| &self.status_items[index] else null;
    }
    for (&self.status_items) |*status_item| {
        if (status_item.active and status_item.id == status_item_id) return status_item;
    }
    return null;
}

fn statusItemSlot(self: anytype, status_item_id: platform.StatusItemId) !@TypeOf(&self.status_items[0]) {
    if (self.command_policy) |policy| {
        const selection = command_policy.slot(policy, &self.status_items, status_item_id, true, self.status_item_count);
        return if (selection.index) |index| &self.status_items[index] else error.InvalidTrayOptions;
    }
    if (findStatusItem(self, status_item_id)) |status_item| return status_item;
    if (self.status_item_count >= self.status_items.len) return error.InvalidTrayOptions;
    for (&self.status_items) |*status_item| {
        if (!status_item.active) return status_item;
    }
    return error.InvalidTrayOptions;
}

fn validateExternalUrl(self: anytype, url: []const u8) !void {
    return authorization.validateExternalUrl(self.authorization_policy, self.options.security.navigation.external_links, url);
}

fn copyInto(buffer: []u8, value: []const u8) ![]const u8 {
    if (value.len > buffer.len) return error.NoSpaceLeft;
    @memcpy(buffer[0..value.len], value);
    return buffer[0..value.len];
}
