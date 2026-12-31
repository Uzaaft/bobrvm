//! macOS virtual keycode → Linux evdev keycode mapping.
//!
//! macOS virtual keycodes (kVK_*) identify physical keys on the ANSI
//! layout; evdev codes are what the guest's input stack expects.

/// Sentinel for unmapped keys.
pub const UNMAPPED: u16 = 0;

/// Map a macOS virtual keycode to an evdev keycode (0 if unmapped).
pub fn macosToEvdev(keycode: u32) u16 {
    if (keycode >= table.len) return UNMAPPED;
    return table[keycode];
}

const table = blk: {
    var t = @as([128]u16, @splat(UNMAPPED));
    // Letters
    t[0x00] = 30; // A
    t[0x01] = 31; // S
    t[0x02] = 32; // D
    t[0x03] = 33; // F
    t[0x04] = 35; // H
    t[0x05] = 34; // G
    t[0x06] = 44; // Z
    t[0x07] = 45; // X
    t[0x08] = 46; // C
    t[0x09] = 47; // V
    t[0x0B] = 48; // B
    t[0x0C] = 16; // Q
    t[0x0D] = 17; // W
    t[0x0E] = 18; // E
    t[0x0F] = 19; // R
    t[0x10] = 21; // Y
    t[0x11] = 20; // T
    t[0x1F] = 24; // O
    t[0x20] = 22; // U
    t[0x22] = 23; // I
    t[0x23] = 25; // P
    t[0x25] = 38; // L
    t[0x26] = 36; // J
    t[0x28] = 37; // K
    t[0x2D] = 49; // N
    t[0x2E] = 50; // M
    // Digits
    t[0x12] = 2; // 1
    t[0x13] = 3; // 2
    t[0x14] = 4; // 3
    t[0x15] = 5; // 4
    t[0x17] = 6; // 5
    t[0x16] = 7; // 6
    t[0x1A] = 8; // 7
    t[0x1C] = 9; // 8
    t[0x19] = 10; // 9
    t[0x1D] = 11; // 0
    // Punctuation
    t[0x18] = 13; // =
    t[0x1B] = 12; // -
    t[0x1E] = 27; // ]
    t[0x21] = 26; // [
    t[0x27] = 40; // '
    t[0x29] = 39; // ;
    t[0x2A] = 43; // backslash
    t[0x2B] = 51; // ,
    t[0x2C] = 53; // /
    t[0x2F] = 52; // .
    t[0x32] = 41; // `
    // ISO / JIS extra keys
    t[0x0A] = 86; // ISO Section -> KEY_102ND
    t[0x5D] = 124; // JIS Yen -> KEY_YEN
    t[0x5E] = 89; // JIS Underscore -> KEY_RO
    t[0x5F] = 121; // JIS Keypad Comma -> KEY_KPCOMMA
    // Numpad
    t[0x41] = 83; // KeypadDecimal -> KEY_KPDOT
    t[0x43] = 55; // KeypadMultiply -> KEY_KPASTERISK
    t[0x45] = 78; // KeypadPlus -> KEY_KPPLUS
    t[0x47] = 69; // KeypadClear -> KEY_NUMLOCK
    t[0x4B] = 98; // KeypadDivide -> KEY_KPSLASH
    t[0x4C] = 96; // KeypadEnter -> KEY_KPENTER
    t[0x4E] = 74; // KeypadMinus -> KEY_KPMINUS
    t[0x51] = 117; // KeypadEquals -> KEY_KPEQUAL
    t[0x52] = 82; // Keypad0 -> KEY_KP0
    t[0x53] = 79; // Keypad1 -> KEY_KP1
    t[0x54] = 80; // Keypad2 -> KEY_KP2
    t[0x55] = 81; // Keypad3 -> KEY_KP3
    t[0x56] = 75; // Keypad4 -> KEY_KP4
    t[0x57] = 76; // Keypad5 -> KEY_KP5
    t[0x58] = 77; // Keypad6 -> KEY_KP6
    t[0x59] = 71; // Keypad7 -> KEY_KP7
    t[0x5B] = 72; // Keypad8 -> KEY_KP8
    t[0x5C] = 73; // Keypad9 -> KEY_KP9
    // Control keys
    t[0x24] = 28; // Return -> ENTER
    t[0x30] = 15; // Tab
    t[0x31] = 57; // Space
    t[0x33] = 14; // Delete -> BACKSPACE
    t[0x35] = 1; // Escape
    t[0x37] = 125; // Command -> LEFTMETA
    t[0x36] = 126; // Right Command -> RIGHTMETA
    t[0x38] = 42; // Shift -> LEFTSHIFT
    t[0x39] = 58; // CapsLock
    t[0x3A] = 56; // Option -> LEFTALT
    t[0x3B] = 29; // Control -> LEFTCTRL
    t[0x3C] = 54; // RShift
    t[0x3D] = 100; // ROption -> RIGHTALT
    t[0x3E] = 97; // RControl
    t[0x6E] = 127; // ContextualMenu -> KEY_COMPOSE
    // Navigation
    t[0x72] = 110; // Help/Insert -> KEY_INSERT
    t[0x73] = 102; // Home
    t[0x74] = 104; // PageUp
    t[0x75] = 111; // ForwardDelete -> DELETE
    t[0x77] = 107; // End
    t[0x79] = 109; // PageDown
    t[0x7B] = 105; // Left
    t[0x7C] = 106; // Right
    t[0x7D] = 108; // Down
    t[0x7E] = 103; // Up
    // Function keys
    t[0x7A] = 59; // F1
    t[0x78] = 60; // F2
    t[0x63] = 61; // F3
    t[0x76] = 62; // F4
    t[0x60] = 63; // F5
    t[0x61] = 64; // F6
    t[0x62] = 65; // F7
    t[0x64] = 66; // F8
    t[0x65] = 67; // F9
    t[0x6D] = 68; // F10
    t[0x67] = 87; // F11
    t[0x6F] = 88; // F12
    break :blk t;
};

// =============================================================================
// Tests
// =============================================================================

const std = @import("std");

test "keymap basics" {
    try std.testing.expectEqual(@as(u16, 30), macosToEvdev(0x00)); // A
    try std.testing.expectEqual(@as(u16, 28), macosToEvdev(0x24)); // Return
    try std.testing.expectEqual(@as(u16, 1), macosToEvdev(0x35)); // Escape
    try std.testing.expectEqual(@as(u16, 103), macosToEvdev(0x7E)); // Up
    try std.testing.expectEqual(UNMAPPED, macosToEvdev(0x7F));
    try std.testing.expectEqual(UNMAPPED, macosToEvdev(9999));
}

test "keymap ISO and numpad keys" {
    try std.testing.expectEqual(@as(u16, 86), macosToEvdev(0x0A)); // ISO section -> KEY_102ND
    try std.testing.expectEqual(@as(u16, 82), macosToEvdev(0x52)); // KP0
    try std.testing.expectEqual(@as(u16, 79), macosToEvdev(0x53)); // KP1
    try std.testing.expectEqual(@as(u16, 80), macosToEvdev(0x54)); // KP2
    try std.testing.expectEqual(@as(u16, 81), macosToEvdev(0x55)); // KP3
    try std.testing.expectEqual(@as(u16, 75), macosToEvdev(0x56)); // KP4
    try std.testing.expectEqual(@as(u16, 76), macosToEvdev(0x57)); // KP5
    try std.testing.expectEqual(@as(u16, 77), macosToEvdev(0x58)); // KP6
    try std.testing.expectEqual(@as(u16, 71), macosToEvdev(0x59)); // KP7
    try std.testing.expectEqual(@as(u16, 72), macosToEvdev(0x5B)); // KP8
    try std.testing.expectEqual(@as(u16, 73), macosToEvdev(0x5C)); // KP9
    try std.testing.expectEqual(@as(u16, 83), macosToEvdev(0x41)); // KPDOT
    try std.testing.expectEqual(@as(u16, 55), macosToEvdev(0x43)); // KPASTERISK
    try std.testing.expectEqual(@as(u16, 78), macosToEvdev(0x45)); // KPPLUS
    try std.testing.expectEqual(@as(u16, 69), macosToEvdev(0x47)); // NUMLOCK
    try std.testing.expectEqual(@as(u16, 98), macosToEvdev(0x4B)); // KPSLASH
    try std.testing.expectEqual(@as(u16, 96), macosToEvdev(0x4C)); // KPENTER
    try std.testing.expectEqual(@as(u16, 74), macosToEvdev(0x4E)); // KPMINUS
    try std.testing.expectEqual(@as(u16, 117), macosToEvdev(0x51)); // KPEQUAL
    try std.testing.expectEqual(@as(u16, 58), macosToEvdev(0x39)); // CAPSLOCK
}
