/*
 * What a program that shares the computer's sound can hear on PipeWire without hearing itself
 * (#226, docs/plan/2027-01-02-shared-sound.md): a trial, no part of HayChat.
 *
 * It opens a capture stream that no session manager connects, watches the registry, and links
 * to it every output stream that is not the left-out program's and not a filter's other half.
 * PipeWire mixes. Once a second it prints the levels of some frequencies in dB, left/right.
 * It remembers at most 256 streams and 256 clients in one run.
 *
 * Only in a container with a PipeWire of its own, as dev/screencast-pipewire-check.sh starts:
 *   cc -std=gnu11 -O2 -Wall $(pkg-config --cflags libpipewire-0.3) shared-sound-probe-linux.c \
 *      $(pkg-config --libs libpipewire-0.3) -lm
 *   a.out [--without-pid PID]... [--only-pid PID] [--keep-filters] SECONDS HZ...
 */
#include <math.h>
#include <pipewire/pipewire.h>
#include <spa/param/audio/format-utils.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define RATE 48000
#define MAX 256

struct port {
	uint32_t id, node;
	int channel; /* 0 FL, 1 FR, 2 mono or other */
	bool input;
};
struct client {
	uint32_t id;
	int pid, secPid;
	bool known;
	struct pw_proxy *proxy;
	struct spa_hook hook;
};
struct node {
	uint32_t id, client;
	int pid;
	bool stream, filter, taken, decided;
	char name[128];
	struct pw_proxy *proxy;
	struct spa_hook hook;
};
struct link {
	uint32_t node, out, in;
	struct pw_proxy *proxy;
	struct spa_hook hook;
};

static struct {
	struct pw_main_loop *loop;
	struct pw_core *core;
	struct pw_registry *registry;
	struct pw_stream *stream;
	struct client clients[MAX];
	int clientCount;
	struct node nodes[MAX];
	struct port ports[MAX * 4];
	struct link *links[MAX * 2];
	int nodeCount, portCount, linkCount;
	int without[8], withoutCount, only, seconds;
	bool keepFilters;
	double hz[8];
	int hzCount;
	float *window;
	int filled, callbacks, second;
	double windowAt, maxGap, lastAt;
	int quantumMax;
} s;

static double nowMS(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static double levelDB(int channel, double hz) {
	double re = 0, im = 0;
	int n = s.filled;
	for (int i = 0; i < n; i++) {
		double w = 0.5 - 0.5 * cos(2 * M_PI * i / n), a = 2 * M_PI * hz * i / RATE;
		re += s.window[2 * i + channel] * w * cos(a);
		im -= s.window[2 * i + channel] * w * sin(a);
	}
	double amp = n ? 4 * sqrt(re * re + im * im) / n : 0;
	return amp > 1e-6 ? 20 * log10(amp) : -120;
}

static struct node *findNode(uint32_t id) {
	for (int i = 0; i < s.nodeCount; i++) {
		if (s.nodes[i].id == id) {
			return &s.nodes[i];
		}
	}
	return NULL;
}

static struct client *findClient(uint32_t id) {
	for (int i = 0; i < s.clientCount; i++) {
		if (s.clients[i].id == id) {
			return &s.clients[i];
		}
	}
	return NULL;
}

// A PulseAudio client's process is on its node; a native one's only on its client.
static int processOf(struct node *n) {
	struct client *c = findClient(n->client);
	return n->pid ? n->pid : c && c->known ? c->pid : 0;
}

static bool wanted(struct node *n) {
	// Whose it is must be known first: a stream nobody can name is never taken.
	if (!n->stream || !n->decided || !processOf(n) || n->id == pw_stream_get_node_id(s.stream)) {
		return false;
	}
	if (n->filter && !s.keepFilters) {
		return false;
	}
	if (s.only) {
		return processOf(n) == s.only;
	}
	for (int i = 0; i < s.withoutCount; i++) {
		if (processOf(n) == s.without[i]) {
			return false;
		}
	}
	return true;
}

static void linkError(void *data, int seq, int res, const char *message) {
	(void)seq;
	(void)res;
	printf("link %u: %s\n", ((struct link *)data)->node, message);
}
static const struct pw_proxy_events linkEvents = {PW_VERSION_PROXY_EVENTS, .error = linkError};

static void connectPorts(void) {
	uint32_t own = pw_stream_get_node_id(s.stream);
	for (int o = 0; o < s.portCount; o++) {
		struct port *out = &s.ports[o];
		struct node *n = findNode(out->node);
		if (out->input || !n || !wanted(n)) {
			continue;
		}
		for (int i = 0; i < s.portCount; i++) {
			struct port *in = &s.ports[i];
			if (in->node != own || !in->input ||
			    (out->channel != 2 && out->channel != in->channel)) {
				continue;
			}
			bool have = false;
			for (int l = 0; l < s.linkCount; l++) {
				have |= s.links[l]->out == out->id && s.links[l]->in == in->id;
			}
			if (have || s.linkCount == MAX * 2) {
				continue;
			}
			char a[16], b[16], c[16], d[16];
			snprintf(a, sizeof a, "%u", n->id);
			snprintf(b, sizeof b, "%u", out->id);
			snprintf(c, sizeof c, "%u", own);
			snprintf(d, sizeof d, "%u", in->id);
			struct pw_properties *p = pw_properties_new(PW_KEY_LINK_OUTPUT_NODE, a,
			    PW_KEY_LINK_OUTPUT_PORT, b, PW_KEY_LINK_INPUT_NODE, c, PW_KEY_LINK_INPUT_PORT, d,
			    PW_KEY_LINK_PASSIVE, "true", NULL);
			struct link *l = s.links[s.linkCount++] = calloc(1, sizeof *l);
			*l = (struct link){n->id, out->id, in->id,
			    pw_core_create_object(
			        s.core, "link-factory", PW_TYPE_INTERFACE_Link, PW_VERSION_LINK, &p->dict, 0),
			    {{0}}};
			pw_proxy_add_listener(l->proxy, &l->hook, &linkEvents, l);
			pw_properties_free(p);
			if (!n->taken) {
				n->taken = true;
				printf("+ taking %s (node %u, pid %d)\n", n->name, n->id, processOf(n));
			}
		}
	}
}

static void nodeInfo(void *data, const struct pw_node_info *info) {
	struct node *n = data;
	if (!(info->change_mask & PW_NODE_CHANGE_MASK_PROPS) || n->decided) {
		return;
	}
	const char *v;
	if ((v = spa_dict_lookup(info->props, PW_KEY_APP_PROCESS_ID))) {
		n->pid = atoi(v);
	}
	if ((v = spa_dict_lookup(info->props, PW_KEY_CLIENT_ID))) {
		n->client = (uint32_t)atoi(v);
	}
	n->filter = spa_dict_lookup(info->props, PW_KEY_NODE_LINK_GROUP) != NULL;
	if ((v = spa_dict_lookup(info->props, PW_KEY_APP_NAME)) ||
	    (v = spa_dict_lookup(info->props, PW_KEY_NODE_NAME))) {
		snprintf(n->name, sizeof n->name, "%s", v);
	}
	n->decided = true;
	printf("  node %u: %s, pid %d%s%s\n", n->id, n->name, processOf(n),
	    n->filter ? ", a filter's output" : "", wanted(n) ? "" : " -> left out (for now)");
	connectPorts();
}
static void clientInfo(void *data, const struct pw_client_info *info) {
	struct client *c = data;
	const char *v;
	if (!info->props) {
		return;
	}
	if ((v = spa_dict_lookup(info->props, PW_KEY_APP_PROCESS_ID))) {
		c->pid = atoi(v);
	}
	if ((v = spa_dict_lookup(info->props, PW_KEY_SEC_PID))) {
		c->secPid = atoi(v);
	}
	if (!c->known) {
		c->known = true;
		printf("  client %u: pid %d, by the socket %d\n", c->id, c->pid, c->secPid);
		connectPorts();
	}
}
static const struct pw_client_events clientEvents = {PW_VERSION_CLIENT_EVENTS, .info = clientInfo};
static const struct pw_node_events nodeEvents = {PW_VERSION_NODE_EVENTS, .info = nodeInfo};

static void global(void *data, uint32_t id, uint32_t permissions, const char *type,
    uint32_t version, const struct spa_dict *props) {
	(void)data;
	(void)permissions;
	(void)version;
	if (!props) {
		return;
	}
	if (!strcmp(type, PW_TYPE_INTERFACE_Node) && s.nodeCount < MAX) {
		const char *class = spa_dict_lookup(props, PW_KEY_MEDIA_CLASS);
		if (!class || strcmp(class, "Stream/Output/Audio")) {
			return;
		}
		struct node *n = &s.nodes[s.nodeCount++];
		*n = (struct node){.id = id, .stream = true};
		n->proxy = pw_registry_bind(s.registry, id, type, PW_VERSION_NODE, 0);
		pw_node_add_listener((struct pw_node *)n->proxy, &n->hook, &nodeEvents, n);
	} else if (!strcmp(type, PW_TYPE_INTERFACE_Client) && s.clientCount < MAX) {
		struct client *c = &s.clients[s.clientCount++];
		*c = (struct client){.id = id};
		c->proxy = pw_registry_bind(s.registry, id, type, PW_VERSION_CLIENT, 0);
		pw_client_add_listener((struct pw_client *)c->proxy, &c->hook, &clientEvents, c);
	} else if (!strcmp(type, PW_TYPE_INTERFACE_Port) && s.portCount < MAX * 4) {
		const char *node = spa_dict_lookup(props, PW_KEY_NODE_ID),
		           *dir = spa_dict_lookup(props, PW_KEY_PORT_DIRECTION);
		const char *channel = spa_dict_lookup(props, PW_KEY_AUDIO_CHANNEL),
		           *monitor = spa_dict_lookup(props, PW_KEY_PORT_MONITOR);
		if (!node || !dir || (monitor && !strcmp(monitor, "true"))) {
			return;
		}
		int c = channel && !strcmp(channel, "FL") ? 0 : channel && !strcmp(channel, "FR") ? 1 : 2;
		s.ports[s.portCount++] = (struct port){id, (uint32_t)atoi(node), c, !strcmp(dir, "in")};
		connectPorts();
	}
}
static void globalRemove(void *data, uint32_t id) {
	(void)data;
	for (int i = 0; i < s.portCount; i++) {
		if (s.ports[i].id == id) {
			s.ports[i] = s.ports[--s.portCount];
		}
	}
	// IDs are given out again within seconds: whatever had this one must be forgotten, or a new
	// program is taken for an old one (its links for made, its process for known).
	for (int i = s.linkCount - 1; i >= 0; i--) {
		struct link *l = s.links[i];
		if (l->out != id && l->in != id) {
			continue;
		}
		spa_hook_remove(&l->hook);
		pw_proxy_destroy(l->proxy);
		free(l);
		s.links[i] = s.links[--s.linkCount];
	}
	struct client *c = findClient(id);
	if (c) {
		c->id = SPA_ID_INVALID, c->known = false;
	}
	struct node *n = findNode(id);
	if (n && n->taken) {
		printf("- %s (node %u) is gone\n", n->name, id);
	}
	if (n) {
		n->stream = false, n->id = SPA_ID_INVALID;
	}
}
static const struct pw_registry_events registryEvents = {
    PW_VERSION_REGISTRY_EVENTS, .global = global, .global_remove = globalRemove};

static void process(void *data) {
	(void)data;
	struct pw_buffer *b;
	double now = nowMS();
	if (s.lastAt && now - s.lastAt > s.maxGap) {
		s.maxGap = now - s.lastAt;
	}
	s.lastAt = now;
	while ((b = pw_stream_dequeue_buffer(s.stream))) {
		struct spa_data *d = &b->buffer->datas[0];
		int frames = (int)(d->chunk->size / 8),
		    take = frames < RATE - s.filled ? frames : RATE - s.filled;
		if (d->data) {
			memcpy(s.window + 2 * s.filled, SPA_PTROFF(d->data, d->chunk->offset, float), take * 8);
		}
		s.filled += take;
		s.callbacks++;
		if (frames > s.quantumMax) {
			s.quantumMax = frames;
		}
		pw_stream_queue_buffer(s.stream, b);
	}
}
static void stateChanged(
    void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
	(void)data;
	(void)old;
	printf("  capture stream: %s %s\n", pw_stream_state_as_string(state), error ? error : "");
	if (state == PW_STREAM_STATE_PAUSED) {
		connectPorts();
	}
}
static const struct pw_stream_events streamEvents = {
    PW_VERSION_STREAM_EVENTS, .state_changed = stateChanged, .process = process};

static void tick(void *data, uint64_t expirations) {
	(void)data;
	(void)expirations;
	printf("second %2d: %5d frames, %3d pieces (up to %d), longest wait %5.1f ms ", ++s.second,
	    s.filled, s.callbacks, s.quantumMax, s.maxGap);
	for (int i = 0; i < s.hzCount; i++) {
		printf("  %g Hz %.0f/%.0f", s.hz[i], s.filled > RATE / 4 ? levelDB(0, s.hz[i]) : -999,
		    s.filled > RATE / 4 ? levelDB(1, s.hz[i]) : -999);
	}
	printf("\n");
	s.filled = s.callbacks = 0;
	s.maxGap = 0;
	s.quantumMax = 0;
	if (s.second >= s.seconds) {
		pw_main_loop_quit(s.loop);
	}
}

int main(int argc, char **argv) {
	setvbuf(stdout, NULL, _IOLBF, 0);
	pw_init(&argc, &argv);
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--without-pid") && i + 1 < argc) {
			s.without[s.withoutCount++] = atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--only-pid") && i + 1 < argc) {
			s.only = atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--keep-filters")) {
			s.keepFilters = true;
		} else if (!s.seconds) {
			s.seconds = atoi(argv[i]);
		} else if (s.hzCount < 8) {
			s.hz[s.hzCount++] = atof(argv[i]);
		}
	}
	s.window = calloc(RATE * 2, sizeof *s.window);
	s.loop = pw_main_loop_new(NULL);
	struct pw_context *context = pw_context_new(pw_main_loop_get_loop(s.loop), NULL, 0);
	s.core = pw_context_connect(context, NULL, 0);
	if (!s.core) {
		fprintf(stderr, "no PipeWire\n");
		return 1;
	}
	static struct spa_hook registryHook, streamHook;
	s.stream = pw_stream_new(s.core, "HayChat shared sound",
	    pw_properties_new(PW_KEY_MEDIA_TYPE, "Audio", PW_KEY_MEDIA_CATEGORY, "Capture",
	        PW_KEY_MEDIA_ROLE, "Screen", PW_KEY_NODE_AUTOCONNECT, "false", PW_KEY_NODE_LATENCY,
	        "960/48000", PW_KEY_NODE_DONT_RECONNECT, "true", NULL));
	pw_stream_add_listener(s.stream, &streamHook, &streamEvents, NULL);
	uint8_t buffer[1024];
	struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
	const struct spa_pod *params[1] = {spa_format_audio_raw_build(&builder, SPA_PARAM_EnumFormat,
	    &SPA_AUDIO_INFO_RAW_INIT(.format = SPA_AUDIO_FORMAT_F32, .channels = 2, .rate = RATE,
	        .position = {SPA_AUDIO_CHANNEL_FL, SPA_AUDIO_CHANNEL_FR}))};
	pw_stream_connect(
	    s.stream, PW_DIRECTION_INPUT, PW_ID_ANY, PW_STREAM_FLAG_MAP_BUFFERS, params, 1);
	s.registry = pw_core_get_registry(s.core, PW_VERSION_REGISTRY, 0);
	pw_registry_add_listener(s.registry, &registryHook, &registryEvents, NULL);
	struct spa_source *timer = pw_loop_add_timer(pw_main_loop_get_loop(s.loop), tick, NULL);
	struct timespec one = {1, 0};
	pw_loop_update_timer(pw_main_loop_get_loop(s.loop), timer, &one, &one, false);
	pw_main_loop_run(s.loop);
	return 0;
}
