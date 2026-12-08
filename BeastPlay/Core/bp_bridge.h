// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Thin C interface over chiaki-ng's library, so Swift only sees plain types.
#ifndef BP_BRIDGE_H
#define BP_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct BPSession BPSession;
typedef struct BPRegist BPRegist;

enum {
	BP_EVENT_CONNECTED = 0,
	BP_EVENT_LOGIN_PIN = 1, // code: 1 if the previous PIN was wrong
	BP_EVENT_QUIT = 2,      // code: quit reason, text: description
	BP_EVENT_RUMBLE = 3,    // code: (left << 8) | right
	BP_EVENT_NICKNAME = 4   // text: console name
};

typedef void (*BPLogFn)(void *user, int level, const char *msg);
typedef bool (*BPVideoFn)(void *user, const uint8_t *buf, size_t size, int32_t frames_lost);
typedef void (*BPAudioFormatFn)(void *user, uint32_t channels, uint32_t rate);
typedef void (*BPAudioFn)(void *user, const int16_t *pcm, size_t frames);
typedef void (*BPEventFn)(void *user, int event, int code, const char *text);

typedef struct {
	const char *host;
	uint8_t regist_key[16];
	uint8_t rp_key[16];
	int height;            // 360, 540, 720 or 1080
	int fps;               // 30 or 60
	uint32_t bitrate_kbps; // 0 keeps chiaki's preset
	bool hevc;
	bool hdr; // ask a PS5 for HDR10; needs hevc
	void *user;
	BPVideoFn video;
	BPAudioFormatFn audio_format;
	BPAudioFn audio;
	BPEventFn event;
	BPLogFn log;
} BPConnectParams;

typedef struct {
	char nickname[33];
	uint8_t mac[6];
	uint8_t regist_key[16];
	uint8_t rp_key[16];
} BPRegisteredHost;

typedef void (*BPRegistFn)(void *user, bool success, const BPRegisteredHost *host);

typedef struct {
	double mbps;         // average encoded picture size at the stream's frame rate, in Mbit/s
	double packet_loss;  // share of video packets lost in the last interval, 0...1
	int32_t frames_lost; // pictures lost since the stream began
	int32_t width;       // size of the pictures the console is sending now, 0 until known
	int32_t height;
} BPStats;

/// Call once before anything else. Returns 0 on success.
/// Also keeps SIGPIPE from closing the app.
int bp_init(void);
/// An open file that gets a line for events that leave no iOS crash report. -1 turns it off.
void bp_set_trail_fd(int fd);
const char *bp_error_string(int code);
bool bp_quit_is_error(int reason);

/// The PSN Account-ID is 8 bytes, given as Base64 (12 characters).
bool bp_parse_account_id(const char *base64, uint8_t out[8]);

int bp_session_start(const BPConnectParams *params, BPSession **out);
/// Stops, joins and frees. Blocks; never call from one of the callbacks.
void bp_session_free(BPSession *session);
int bp_session_set_controller(BPSession *session, uint32_t buttons, uint8_t l2, uint8_t r2,
	int16_t left_x, int16_t left_y, int16_t right_x, int16_t right_y);
int bp_session_set_login_pin(BPSession *session, const char *pin);
/// How the video is arriving. All zero until known or without a session.
void bp_session_stats(BPSession *session, BPStats *out);
int bp_session_rest_mode(BPSession *session);

/// Registers with a PS5 using the 8-digit PIN from Settings > System > Remote Play.
int bp_regist_start(const char *host, const char *account_id_base64, uint32_t pin,
	void *user, BPRegistFn callback, BPLogFn log, BPRegist **out);
/// Cancels if still running, joins and frees. Never call from the callback.
void bp_regist_free(BPRegist *regist);

/// Wakes a PS5 from rest mode.
int bp_wake(const char *host, const uint8_t regist_key[16]);

#endif
