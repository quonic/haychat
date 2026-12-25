#+private
package motion

import "../dbusload"
import "core:sync"
import "core:time"

PORTAL_NAME :: "org.freedesktop.portal.Desktop"
PORTAL_PATH :: "/org/freedesktop/portal/desktop"
PORTAL_SETTINGS :: "org.freedesktop.portal.Settings"
// The one for every desktop, and GNOME's own, which its portal has had for longer.
APPEARANCE :: "org.freedesktop.appearance"
APPEARANCE_KEY :: "reduced-motion"
GNOME_INTERFACE :: "org.gnome.desktop.interface"
GNOME_INTERFACE_KEY :: "enable-animations"

ANSWER_WAIT_MS :: 100

Portal :: struct {
	dbus:       dbusload.DBusSymbols,
	connection: ^dbusload.DBusConnection,
	reader:     ^Reader,
}

desktopReducesMotion :: proc(reader: ^Reader) -> bool {
	portal := Portal {
		reader = reader,
	}
	message: [256]u8
	if _, loaded := dbusload.dbusLoad(&portal.dbus, message[:]); !loaded {
		return false
	}
	defer dbusload.dbusUnload(&portal.dbus)
	if !Portal_connect(&portal) {
		return false
	}
	defer {
		portal.dbus.connection_close(portal.connection)
		portal.dbus.connection_unref(portal.connection)
	}
	// 1 is reduced, 0 no preference.
	if value, ok := Portal_read(&portal, APPEARANCE, APPEARANCE_KEY); ok {
		return value == 1
	}
	animated, ok := Portal_read(&portal, GNOME_INTERFACE, GNOME_INTERFACE_KEY)
	return ok && animated == 0
}

Portal_connect :: proc(portal: ^Portal) -> bool {
	dbus := &portal.dbus
	error: dbusload.DBusError
	dbus.error_init(&error)
	defer dbus.error_free(&error)
	if len(portal.reader.busAddress) == 0 {
		portal.connection = dbus.bus_get_private(dbusload.DBUS_BUS_SESSION, &error)
	} else {
		address: [256]u8
		copy(address[:len(address) - 1], portal.reader.busAddress)
		portal.connection = dbus.connection_open_private(cstring(raw_data(address[:])), &error)
		if portal.connection != nil && !dbus.bus_register(portal.connection, &error) {
			dbus.connection_close(portal.connection)
			dbus.connection_unref(portal.connection)
			portal.connection = nil
		}
	}
	if portal.connection == nil {
		return false
	}
	dbus.connection_set_exit_on_disconnect(portal.connection, false)
	return true
}

// A number or a yes (1) or no (0) of the desktop's settings. Waits for the answer in short steps,
// so that the client can close meanwhile.
Portal_read :: proc(portal: ^Portal, namespace, key: string) -> (value: u32, ok: bool) {
	dbus := &portal.dbus
	// Read, not the newer ReadOne: every version of the portal has it.
	call := dbus.message_new_method_call(PORTAL_NAME, PORTAL_PATH, PORTAL_SETTINGS, "Read")
	if call == nil {
		return
	}
	defer dbus.message_unref(call)
	writer := dbusload.dbusWriter(dbus, call)
	dbusload.DBusWriter_string(&writer, namespace)
	dbusload.DBusWriter_string(&writer, key)
	serial: u32
	if !writer.ok || !dbus.connection_send(portal.connection, call, &serial) {
		return
	}
	dbus.connection_flush(portal.connection)
	asked := time.tick_now()
	for !sync.atomic_load(&portal.reader.stopping) {
		if time.tick_since(asked) >= portal.reader.patience.answer {
			return
		}
		if !dbus.connection_read_write(portal.connection, ANSWER_WAIT_MS) {
			return
		}
		for {
			message := dbus.connection_pop_message(portal.connection)
			if message == nil {
				break
			}
			defer dbus.message_unref(message)
			// The call before this one may have waited too long, and be answered now.
			if dbus.message_get_reply_serial(message) != serial {
				continue
			}
			switch dbus.message_get_type(message) {
			case dbusload.DBUS_MESSAGE_TYPE_ERROR:
				return
			case dbusload.DBUS_MESSAGE_TYPE_METHOD_RETURN:
				return Portal_value(portal, message)
			}
		}
	}
	return
}

// Read puts the value into a variant within a variant.
Portal_value :: proc(
	portal: ^Portal,
	message: ^dbusload.DBusMessage,
) -> (
	value: u32,
	ok: bool,
) {
	dbus := &portal.dbus
	iter: dbusload.DBusMessageIter
	if !dbus.message_iter_init(message, &iter) {
		return
	}
	for _ in 0 ..< 4 {
		if dbus.message_iter_get_arg_type(&iter) != .Variant {
			break
		}
		inner: dbusload.DBusMessageIter
		dbus.message_iter_recurse(&iter, &inner)
		iter = inner
	}
	if yes, isBool := dbusload.dbusReadBool(dbus, &iter); isBool {
		return u32(yes), true
	}
	return dbusload.dbusReadU32(dbus, &iter)
}
