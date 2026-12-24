# The VM's end of `dev/windows-vm.sh link` (dev/windows-vm/link.py has the host's): programs in
# the VM send UDP to 127.0.0.1:PORT, and every datagram goes to the host with a two-byte number
# for the program's socket in front, over the one UDP flow the host opened to port 40123. The
# host speaks first because host firewalls let a VM's own connections to the host in only for
# DHCP, DNS and the like.
param([Parameter(Mandatory)][int]$Port, [int]$LinkPort = 40123)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Threading;

public static class HayChatLink {
	static readonly object gate = new object();
	static readonly Dictionary<string, ushort> ids = new Dictionary<string, ushort>();
	static readonly List<EndPoint> clients = new List<EndPoint>();
	static volatile EndPoint host;
	static Socket local, link;

	static Socket Open(IPAddress address, int port) {
		var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
		s.ReceiveBufferSize = s.SendBufferSize = 4 << 20;
		// SIO_UDP_CONNRESET off: a closed client must not end the receive loop.
		s.IOControl(-1744830452, new byte[4], null);
		s.Bind(new IPEndPoint(address, port));
		return s;
	}

	static void FromClients() {
		var buffer = new byte[65536];
		while (true) {
			EndPoint from = new IPEndPoint(IPAddress.Any, 0);
			int n = local.ReceiveFrom(buffer, 2, buffer.Length - 2, SocketFlags.None, ref from);
			ushort id;
			lock (gate) {
				if (!ids.TryGetValue(from.ToString(), out id)) {
					id = (ushort)clients.Count;
					ids[from.ToString()] = id;
					clients.Add(from);
				}
			}
			buffer[0] = (byte)(id & 255);
			buffer[1] = (byte)(id >> 8);
			var to = host;
			if (to != null) link.SendTo(buffer, n + 2, SocketFlags.None, to);
		}
	}

	public static void Run(int port, int linkPort) {
		local = Open(IPAddress.Loopback, port);
		link = Open(IPAddress.Any, linkPort);
		var thread = new Thread(FromClients);
		thread.IsBackground = true;
		thread.Start();
		Console.WriteLine("link ready");
		var buffer = new byte[65536];
		while (true) {
			EndPoint from = new IPEndPoint(IPAddress.Any, 0);
			int n = link.ReceiveFrom(buffer, ref from);
			host = from;
			if (n < 2) continue; // the host's keep-alive
			int id = buffer[0] | buffer[1] << 8;
			EndPoint to = null;
			lock (gate) { if (id < clients.Count) to = clients[id]; }
			if (to != null) local.SendTo(buffer, 2, n - 2, SocketFlags.None, to);
		}
	}
}
'@
[HayChatLink]::Run($Port, $LinkPort)
