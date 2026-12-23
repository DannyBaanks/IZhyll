//! Texts of the sidebar, the detail bar and the folder dialog.

const std = @import("std");

pub const Count = struct {
    one: []const u8,
    many: []const u8,

    pub fn of(self: Count, n: u64) []const u8 {
        return if (n == 1) self.one else self.many;
    }
};

pub const Strings = struct {
    waiting: []const u8 = "Waiting for you",
    working: []const u8 = "Working",
    terminals: []const u8 = "Terminals",
    asleep: []const u8 = "Asleep",
    terminal: []const u8 = "Terminal",
    new_session: []const u8 = "New session",
    ended: []const u8 = "Ended",
    panes: Count = .{ .one = "pane", .many = "panes" },
    home: []const u8 = "Home",
    now: []const u8 = "now",
    read_only: []const u8 = "Read only",
    no_delete: []const u8 = "Can edit, not delete",
    can_edit: []const u8 = "Can edit",
    unprotected: []const u8 = "Unprotected",
    dash_panel: []const u8 = "claude-dash panel",
    fixed_panel: []const u8 = "The claude-dash panel always runs unprotected. Open a terminal to choose its permission.",
    undo: []const u8 = "Undo",
    denied: Count = .{ .one = "blocked", .many = "blocked" },
    allowed: Count = .{ .one = "allowed", .many = "allowed" },
    receipts: []const u8 = "Receipts",
    no_receipts: []const u8 = "Every command will show up here",
    receipts_off: []const u8 = "Off. Turn on with --receipts FILE",
    dismiss: []const u8 = "Dismiss",
    busy_terminal: []const u8 = "Something is running in that terminal. End it to change its permission.",
    fixed_agent: []const u8 = "An agent keeps the permission it was opened with.",
    protect_home: []const u8 = "Choose a project folder, not your whole home folder.",
    new_session_in: []const u8 = "New session in",
    change: []const u8 = "Change",
    pick_folder: [:0]const u8 = "Which folder?",
    no_dialog: []const u8 = "Install zenity to pick folders with the GNOME dialog.",
    wake_no_folder: []const u8 = "The folder of that session is gone.",
    wake_in_home: []const u8 = "That session works in your whole home folder. Open it from its dash.",
};

const spanish = Strings{
    .waiting = "Te esperan",
    .working = "Trabajando",
    .terminals = "Terminales",
    .asleep = "Dormidas",
    .terminal = "Terminal",
    .new_session = "Sesión nueva",
    .ended = "Terminó",
    .panes = .{ .one = "panel", .many = "paneles" },
    .home = "Inicio",
    .now = "ahora",
    .read_only = "Solo lectura",
    .no_delete = "Edita, no borra",
    .can_edit = "Puede editar",
    .unprotected = "Sin protección",
    .dash_panel = "Panel de claude-dash",
    .fixed_panel = "El panel de claude-dash siempre va sin protección. Abre una terminal para elegir su permiso.",
    .undo = "Deshacer",
    .denied = .{ .one = "bloqueo", .many = "bloqueos" },
    .allowed = .{ .one = "permitido", .many = "permitidos" },
    .receipts = "Recibos",
    .no_receipts = "Aquí saldrá cada comando",
    .receipts_off = "Apagados. Actívalos con --receipts",
    .dismiss = "Entendido",
    .busy_terminal = "Hay algo en marcha en esa terminal. Termínalo para cambiar su permiso.",
    .fixed_agent = "Un agente conserva el permiso con el que se abrió.",
    .protect_home = "Elige la carpeta de un proyecto, no toda tu carpeta personal.",
    .new_session_in = "Nueva sesión en",
    .change = "Cambiar",
    .pick_folder = "¿A qué carpeta vamos?",
    .no_dialog = "Instala zenity para elegir carpetas con la ventana de GNOME.",
    .wake_no_folder = "La carpeta de esa sesión ya no existe.",
    .wake_in_home = "Esa sesión trabaja en toda tu carpeta personal. Ábrela desde su dash.",
};

/// `locale` is a value such as "es_MX.UTF-8".
pub fn forLocale(locale: []const u8) *const Strings {
    return if (std.mem.startsWith(u8, locale, "es")) &spanish else &.{};
}

test "Spanish locales get Spanish, the rest English" {
    try std.testing.expectEqualStrings("Te esperan", forLocale("es_MX.UTF-8").waiting);
    try std.testing.expectEqualStrings("Waiting for you", forLocale("C.UTF-8").waiting);
    try std.testing.expectEqualStrings("Waiting for you", forLocale("").waiting);
}
