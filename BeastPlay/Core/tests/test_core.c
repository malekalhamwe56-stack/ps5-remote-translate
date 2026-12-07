// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Host tests. They do not need a console; network cases use 127.0.0.1.
#include "bp_annexb.h"
#include "bp_bridge.h"
#include "bp_ring.h"

#include <arpa/inet.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static int failures = 0;
#define CHECK(cond, name) do { \
	if(cond) printf("PASS %s\n", name); \
	else { printf("FAIL %s (line %d)\n", name, __LINE__); failures++; } \
	fflush(stdout); \
} while(0)

static void test_account_id(void)
{
	uint8_t id[8];
	const uint8_t expected[8] = { 1, 2, 3, 4, 5, 6, 7, 8 };
	CHECK(bp_parse_account_id("AQIDBAUGBwg=", id) && !memcmp(id, expected, 8), "account id decodes");
	CHECK(!bp_parse_account_id("AQID", id), "short account id rejected");
	CHECK(!bp_parse_account_id("not base64!!", id), "garbage account id rejected");
	CHECK(!bp_parse_account_id(NULL, id), "null account id rejected");
}

static void test_annexb(void)
{
	// SPS (4-byte start code), PPS (3-byte), two slices, trailing zero before a start code.
	const uint8_t stream[] = { 0,0,0,1, 0x67,0xaa, 0,0,1, 0x68,0xbb, 0,0,0,1, 0x65,1,2,3, 0, 0,0,1, 0x41,4 };
	size_t pos = 0;
	BPNal nal;
	BPNalKind kinds[8];
	size_t sizes[8], n = 0;
	while(n < 8 && bp_annexb_next(stream, sizeof(stream), &pos, &nal))
	{
		kinds[n] = bp_nal_kind(&nal, false);
		sizes[n++] = nal.size;
	}
	CHECK(n == 4 && kinds[0] == BP_NAL_SPS && kinds[1] == BP_NAL_PPS && kinds[2] == BP_NAL_OTHER, "h264 NAL split and kinds");
	CHECK(n == 4 && sizes[0] == 2 && sizes[1] == 2 && sizes[2] == 4 && sizes[3] == 2, "NAL sizes exclude start-code zeros");

	uint8_t out[64];
	const uint8_t avcc[] = { 0,0,0,4, 0x65,1,2,3, 0,0,0,2, 0x41,4 };
	size_t len = bp_annexb_to_avcc(stream, sizeof(stream), false, out, sizeof(out));
	CHECK(len == sizeof(avcc) && !memcmp(out, avcc, len), "length-prefixed output");
	CHECK(bp_annexb_to_avcc(stream, sizeof(stream), false, out, 9) == 0, "too-small buffer is refused");

	const uint8_t hevc[] = { 0,0,1, 0x40,1, 0,0,1, 0x42,1, 0,0,1, 0x44,1, 0,0,1, 0x26,1,9 };
	pos = 0;
	n = 0;
	while(n < 8 && bp_annexb_next(hevc, sizeof(hevc), &pos, &nal))
		kinds[n++] = bp_nal_kind(&nal, true);
	CHECK(n == 4 && kinds[0] == BP_NAL_VPS && kinds[1] == BP_NAL_SPS && kinds[2] == BP_NAL_PPS && kinds[3] == BP_NAL_OTHER, "hevc NAL kinds");

	pos = 0;
	const uint8_t empty[] = { 0,0 };
	CHECK(!bp_annexb_next(empty, sizeof(empty), &pos, &nal), "no start code, no NAL");
}

#define STRESS_TOTAL 2000000
static void *ring_writer(void *user)
{
	BPRing *ring = user;
	int sent = 0;
	while(sent < STRESS_TOTAL)
	{
		int16_t chunk[97];
		int n = STRESS_TOTAL - sent < 97 ? STRESS_TOTAL - sent : 97;
		for(int i = 0; i < n; i++)
			chunk[i] = (int16_t)((sent + i) % 30000);
		sent += (int)bp_ring_write(ring, chunk, (size_t)n);
	}
	return NULL;
}

static void test_ring(void)
{
	BPRing *ring = bp_ring_create(8);
	const int16_t in[10] = { 0,1,2,3,4,5,6,7,8,9 };
	int16_t out[10] = { 0 };
	CHECK(bp_ring_write(ring, in, 10) == 8, "ring stops when full");
	CHECK(bp_ring_read(ring, out, 3) == 3 && out[2] == 2, "ring reads in order");
	bp_ring_skip(ring, 2);
	CHECK(bp_ring_write(ring, in, 4) == 4 && bp_ring_available(ring) == 7, "ring wraps and counts");
	CHECK(bp_ring_read(ring, out, 10) == 7 && out[0] == 5 && out[3] == 0 && out[6] == 3, "ring contents after wrap");
	bp_ring_free(ring);

	ring = bp_ring_create(512);
	pthread_t writer;
	pthread_create(&writer, NULL, ring_writer, ring);
	int got = 0, bad = 0;
	while(got < STRESS_TOTAL)
	{
		int16_t chunk[61];
		size_t n = bp_ring_read(ring, chunk, 61);
		for(size_t i = 0; i < n; i++)
			bad += chunk[i] != (int16_t)((got + (int)i) % 30000);
		got += (int)n;
	}
	pthread_join(writer, NULL);
	CHECK(bad == 0, "ring keeps order across two threads");
	bp_ring_free(ring);
}

typedef struct {
	pthread_mutex_t mutex;
	pthread_cond_t cond;
	int done, success, code;
} Wait;

static void wait_done(Wait *w)
{
	struct timespec until;
	clock_gettime(CLOCK_REALTIME, &until);
	until.tv_sec += 20;
	pthread_mutex_lock(&w->mutex);
	while(!w->done && !pthread_cond_timedwait(&w->cond, &w->mutex, &until)) {}
	pthread_mutex_unlock(&w->mutex);
}

static void signal_done(Wait *w, int success, int code)
{
	pthread_mutex_lock(&w->mutex);
	w->done = 1;
	w->success = success;
	w->code = code;
	pthread_cond_signal(&w->cond);
	pthread_mutex_unlock(&w->mutex);
}

static void on_event(void *user, int event, int code, const char *text)
{
	(void)text;
	if(event == BP_EVENT_QUIT)
		signal_done(user, 0, code);
}

static void on_regist(void *user, bool success, const BPRegisteredHost *host)
{
	(void)host;
	signal_done(user, success, 0);
}

static void test_session_without_console(void)
{
	Wait w = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0, 0, 0 };
	BPConnectParams p;
	memset(&p, 0, sizeof(p));
	p.host = "127.0.0.1";
	memcpy(p.regist_key, "0123abcd", 8);
	p.height = 1080;
	p.fps = 60;
	p.hevc = true;
	p.user = &w;
	p.event = on_event;

	BPSession *s = NULL;
	int err = bp_session_start(&p, &s);
	CHECK(err == 0 && s, "session starts");
	if(!s)
		return;
	bp_session_set_controller(s, 1, 0, 255, 100, -100, 0, 0); // before connect: must not crash
	wait_done(&w);
	CHECK(w.done && bp_quit_is_error(w.code), "unreachable console reports an error quit");
	bp_session_free(s);

	p.host = "";
	CHECK(bp_session_start(&p, &s) != 0 && !s, "empty host rejected");
	p.host = "no-such-host.invalid";
	CHECK(bp_session_start(&p, &s) != 0 && !s, "unresolvable host fails cleanly");
}

static void test_regist_without_console(void)
{
	BPRegist *r = NULL;
	CHECK(bp_regist_start("127.0.0.1", "bad", 12345678, NULL, on_regist, NULL, &r) != 0 && !r, "bad account id stops pairing");

	Wait w = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0, 1, 0 };
	int err = bp_regist_start("127.0.0.1", "AQIDBAUGBwg=", 12345678, &w, on_regist, NULL, &r);
	CHECK(err == 0 && r, "pairing starts");
	if(!r)
		return;
	wait_done(&w);
	CHECK(w.done && !w.success, "pairing without a console reports failure");
	bp_regist_free(r);
}

static void test_wake_packet(void)
{
	int sock = socket(AF_INET, SOCK_DGRAM, 0);
	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_port = htons(9302); // PS5 discovery port
	addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	struct timeval timeout = { 3, 0 };
	setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
	if(bind(sock, (struct sockaddr *)&addr, sizeof(addr)))
	{
		CHECK(0, "bind test port 9302");
		return;
	}
	uint8_t key[16] = { 0 };
	memcpy(key, "1a2b3c4d", 8);
	CHECK(bp_wake("127.0.0.1", key) == 0, "wake call succeeds");
	char buf[512] = { 0 };
	ssize_t n = recv(sock, buf, sizeof(buf) - 1, 0);
	CHECK(n > 0 && strstr(buf, "WAKEUP") && strstr(buf, "user-credential:439041101"), "wake packet carries the credential");
	close(sock);

	uint8_t bad[16] = { 'z', 'z' };
	CHECK(bp_wake("127.0.0.1", bad) != 0, "non-hex key rejected");
}

static void test_closed_peer_does_not_kill(void)
{
	int note[2], dead[2];
	CHECK(pipe(note) == 0 && pipe(dead) == 0, "test pipes");
	close(dead[0]);
	bp_set_trail_fd(note[1]);
	ssize_t n = write(dead[1], "x", 1); // ends the process without the handler
	CHECK(n < 0 && errno == EPIPE, "write to a closed peer fails instead of ending the app");
	char buf[64] = { 0 };
	CHECK(read(note[0], buf, sizeof(buf) - 1) > 0 && strstr(buf, "SIGPIPE"), "SIGPIPE is noted in the trail");
	bp_set_trail_fd(-1);
	close(dead[1]);
	close(note[0]);
	close(note[1]);
}

int main(void)
{
	CHECK(bp_init() == 0, "library init");
	test_account_id();
	test_annexb();
	test_ring();
	test_wake_packet();
	test_session_without_console();
	test_regist_without_console();
	test_closed_peer_does_not_kill();
	printf("%s (%d failures)\n", failures ? "FAILED" : "ALL PASSED", failures);
	return failures ? 1 : 0;
}
