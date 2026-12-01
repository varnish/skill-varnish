vcl 4.1;

# WebSockets through Varnish Cache 9.x (HTTP/1.1 Upgrade only).
# Docs: ../references/vcl-cookbook.md#websockets
#
# Use: copy next to your main VCL and add, before your own vcl_recv:
#     include "./websockets.vcl";   # "./" = next to the including file
# Put it first so no later code rewrites or caches the handshake.
#
# After return (pipe) Varnish only copies bytes in both directions:
# no more VCL, no caching, and later requests on that connection are
# not logged. Timeouts that apply: pipe_timeout (idle, default 60s) and
# pipe_task_deadline / bereq.task_deadline (total duration, 0 = none).
# Varnish does not offer WebSockets over HTTP/2 (RFC 8441), so browsers
# open them over HTTP/1.1 even when the page uses h2.

sub vcl_recv {
	if (req.http.Upgrade ~ "(?i)websocket") {
		# Optional: send WebSockets to a dedicated backend.
		# set req.backend_hint = ws_backend;
		return (pipe);
	}
}

sub vcl_pipe {
	if (req.http.Upgrade) {
		# Varnish forces "Connection: close" on piped requests; the
		# handshake needs "Connection: Upgrade" and "Upgrade: websocket".
		set bereq.http.Upgrade = req.http.Upgrade;
		set bereq.http.Connection = req.http.Connection;
		# Optional hard cap on the socket's total lifetime
		# (0s = use the pipe_task_deadline parameter):
		# set bereq.task_deadline = 1h;
	}
}
