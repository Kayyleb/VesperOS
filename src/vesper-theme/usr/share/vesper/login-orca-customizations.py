"""login-orca-customizations.py: Orca on the login screen speaks, and does nothing else.

/usr/lib/vesper/login-screen-reader puts this in Orca's folder of the login screen's account, as
orca-customizations.py, which Orca reads when it starts. What is set here wins over its settings.
Written for Orca 48. If a part of it that this replaces isn't there, Orca ends: rather no screen
reader than one that opens its settings before anybody has logged in.

Author: Kayyleb
Created: 2026-12-29
License: GPL-3.0-or-later
"""


def nothing(*_args, **_named):
    """In place of what would open something."""


def replace(where, name, new):
    getattr(where, name)
    setattr(where, name, new)


def only_speak():
    from gi.repository import Gtk
    from orca import learn_mode_presenter, settings

    # Orca doesn't speak what is typed into a password field. While a password is checked, though,
    # the keyboard is in no field, and here nothing but passwords and names is typed.
    replace(settings, "enableKeyEcho", False)
    # Learn mode speaks every key, and would stay on for whoever comes next. Its command knows the
    # old function until it is set up again.
    replace(learn_mode_presenter.LearnModePresenter, "start", nothing)
    learn_mode_presenter.get_presenter().get_handlers(True)
    # Nobody has logged in yet: no settings, no search, no menus, and no help, which would start
    # another program.
    replace(Gtk, "show_uri", nothing)
    for name in ("present", "present_with_time", "show", "show_all", "show_now"):
        replace(Gtk.Window, name, nothing)
    for name in ("popup", "popup_at_pointer", "popup_at_rect", "popup_at_widget"):
        replace(Gtk.Menu, name, nothing)


try:
    only_speak()
except Exception as error:
    # Orca goes on after any other exception.
    raise SystemExit(f"Not made for this Orca, so there is none on the login screen: {error!r}") from error
