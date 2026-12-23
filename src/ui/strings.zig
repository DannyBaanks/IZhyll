//! Texts of the sidebar, the detail bar and the folder dialog.

const std = @import("std");

pub const Strings = struct {
    waiting: []const u8 = "Waiting for you",
    working: []const u8 = "Working",
    terminals: []const u8 = "Terminals",
    asleep: []const u8 = "Asleep",
    terminal: []const u8 = "Terminal",
    new_session: []const u8 = "New session",
    ended: []const u8 = "Ended",
    panes: []const u8 = "panes",
    home: []const u8 = "Home",
    now: []const u8 = "now",
    read_only: []const u8 = "Read only",
    no_delete: []const u8 = "Can edit, not delete",
    can_edit: []const u8 = "Can edit",
    undo: []const u8 = "Undo",
    denied: []const u8 = "blocked",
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
    .panes = "paneles",
    .home = "Inicio",
    .now = "ahora",
    .read_only = "Solo lectura",
    .no_delete = "Edita, no borra",
    .can_edit = "Puede editar",
    .undo = "Deshacer",
    .denied = "bloqueos",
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
