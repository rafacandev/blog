const Settings = imports.ui.settings;
const Main = imports.ui.main;

const UUID = 'vertical-resize@local';

// Bound to the settings object; values are kept in sync with the settings UI.
const preferences = {
    topShortcut: '<Super>g',
    topHeight: 60,
    bottomShortcut: '<Super>b',
    bottomHeight: 40,
};

let settings = null;
let hotkeysActive = false;

function resize(edge) {
    const window = global.display.get_focus_window();
    if (!window)
        return;

    if (window.get_maximized() !== 0 || window.is_fullscreen())
        return;

    const workspace = global.display.get_workspace_manager()
        .get_workspace_by_index(window.get_workspace().index());
    const workArea = workspace.get_work_area_for_monitor(window.get_monitor());
    if (!workArea)
        return;

    const heightKey = edge === 'top' ? 'top-height' : 'bottom-height';
    const percent = settings.getValue(heightKey);
    const height = Math.max(1, Math.round(workArea.height * percent / 100));
    const y = edge === 'top'
        ? workArea.y
        : workArea.y + workArea.height - height;

    window.move_resize_frame(true, workArea.x, y, workArea.width, height);
}

function addHotkeys() {
    hotkeysActive = true;
    Main.keybindingManager.addHotKey(UUID + '-top', settings.getValue('top-shortcut'), () => resize('top'));
    Main.keybindingManager.addHotKey(UUID + '-bottom', settings.getValue('bottom-shortcut'), () => resize('bottom'));
}

function removeHotkeys() {
    if (!hotkeysActive)
        return;

    Main.keybindingManager.removeHotKey(UUID + '-top');
    Main.keybindingManager.removeHotKey(UUID + '-bottom');
    hotkeysActive = false;
}

function onShortcutChanged() {
    if (!hotkeysActive)
        return;

    removeHotkeys();
    addHotkeys();
}

function init(metadata) {
    // Settings and hotkeys are set up in enable().
}

function enable() {
    settings = new Settings.ExtensionSettings(preferences, UUID);
    settings.bindProperty(Settings.BindingDirection.IN, 'top-shortcut', 'topShortcut', onShortcutChanged, null);
    settings.bindProperty(Settings.BindingDirection.IN, 'bottom-shortcut', 'bottomShortcut', onShortcutChanged, null);
    addHotkeys();
}

function disable() {
    removeHotkeys();
    if (settings) {
        settings.unbindProperty('top-shortcut');
        settings.unbindProperty('bottom-shortcut');
        settings = null;
    }
}
