"""login-orca-customizations.py: Orca on the login screen speaks, and does nothing else.

/usr/lib/vesper/login-screen-reader puts this in Orca's folder of the login screen's account, as
orca-customizations.py, which Orca reads when it starts. What is set here wins over its settings.

Author: Kayyleb
Created: 2026-12-29
License: GPL-3.0-or-later
"""
import orca.settings
from gi.repository import Gtk

# Orca doesn't speak what is typed into a password field. While a password is checked, though, the
# keyboard is in no field, and here nothing but passwords and names is typed.
orca.settings.enableKeyEcho = False


def nothing(*_args, **_named):
    """In place of what would open a window."""


# Nobody has logged in yet: no settings, no search and no help, which would start another program.
Gtk.show_uri = nothing
for name in ("present", "present_with_time", "show", "show_all", "show_now"):
    setattr(Gtk.Window, name, nothing)
