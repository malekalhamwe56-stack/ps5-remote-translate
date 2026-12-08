// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#include "bp_bridge.h"

#include <chiaki/base64.h>
#include <chiaki/common.h>
#include <chiaki/discovery.h>
#include <chiaki/opusdecoder.h>
#include <chiaki/regist.h>
#include <chiaki/session.h>
#include <chiaki/thread.h>
#include <chiaki/videoreceiver.h>

#ifdef __APPLE__
#include <pthread/qos.h>
#endif
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct BPSession {
	ChiakiSession session;
	ChiakiOpusDecoder opus;
	ChiakiLog log;
	BPConnectParams params;
	// Copied on the video thread, shown by the app.
	int32_t frames_lost;
	int32_t width;
	int32_t height;
	int32_t pictures_since_idr_request;
};

struct BPRegist {
	ChiakiRegist regist;
	ChiakiLog log;
	void *user;
	BPRegistFn callback;
	BPLogFn log_fn;
};

static volatile sig_atomic_t trail_fd = -1;

void bp_set_trail_fd(int fd)
{
	trail_fd = fd;
}

// Only write(): this also runs inside a signal handler.
static void trail_write(const char *text, size_t size)
{
	int fd = trail_fd;
	if(fd >= 0)
	{
		ssize_t written = write(fd, text, size);
		(void)written;
	}
}

// Writing to a socket the other side closed raises SIGPIPE, which by default
// ends an iOS app without a crash report. The write then fails with EPIPE instead.
static void on_sigpipe(int signum)
{
	(void)signum;
	static const char line[] = "SIGPIPE (ignored)\n";
	trail_write(line, sizeof(line) - 1);
}

static void on_exit_called(void)
{
	static const char line[] = "exit() was called inside the app\n";
	trail_write(line, sizeof(line) - 1);
}

#ifdef __APPLE__
// chiaki's threads start without a priority class, and iOS may then delay the one that
// reads video from the network long enough to lose packets.
static void thread_priority(ChiakiThreadName name, void *user)
{
	(void)user;
	if(name == CHIAKI_THREAD_NAME_TAKION || name == CHIAKI_THREAD_NAME_FEEDBACK)
		pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}
#endif

int bp_init(void)
{
#ifdef __APPLE__
	chiaki_thread_set_affinity_cb(thread_priority, NULL);
#endif
	struct sigaction action;
	memset(&action, 0, sizeof(action));
	action.sa_handler = on_sigpipe;
	sigemptyset(&action.sa_mask);
	action.sa_flags = SA_RESTART;
	sigaction(SIGPIPE, &action, NULL);
	atexit(on_exit_called);
	return (int)chiaki_lib_init();
}

const char *bp_error_string(int code)
{
	return chiaki_error_string((ChiakiErrorCode)code);
}

bool bp_quit_is_error(int reason)
{
	return chiaki_quit_reason_is_error((ChiakiQuitReason)reason);
}

bool bp_parse_account_id(const char *base64, uint8_t out[8])
{
	if(!base64 || strlen(base64) != 12)
		return false;
	uint8_t buf[16];
	size_t size = sizeof(buf);
	if(chiaki_base64_decode(base64, 12, buf, &size) != CHIAKI_ERR_SUCCESS || size != CHIAKI_PSN_ACCOUNT_ID_SIZE)
		return false;
	memcpy(out, buf, CHIAKI_PSN_ACCOUNT_ID_SIZE);
	return true;
}

// ---- session ----

static void session_log(ChiakiLogLevel level, const char *msg, void *user)
{
	BPSession *s = user;
	if(s->params.log)
		s->params.log(s->params.user, (int)level, msg);
}

static void session_event(ChiakiEvent *event, void *user)
{
	BPSession *s = user;
	if(!s->params.event)
		return;
	void *u = s->params.user;
	switch(event->type)
	{
		case CHIAKI_EVENT_CONNECTED:
			s->params.event(u, BP_EVENT_CONNECTED, 0, NULL);
			break;
		case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
			s->params.event(u, BP_EVENT_LOGIN_PIN, event->login_pin_request.pin_incorrect ? 1 : 0, NULL);
			break;
		case CHIAKI_EVENT_QUIT:
			s->params.event(u, BP_EVENT_QUIT, (int)event->quit.reason,
				event->quit.reason_str ? event->quit.reason_str : chiaki_quit_reason_string(event->quit.reason));
			break;
		case CHIAKI_EVENT_RUMBLE:
			s->params.event(u, BP_EVENT_RUMBLE, (event->rumble.left << 8) | event->rumble.right, NULL);
			break;
		case CHIAKI_EVENT_NICKNAME_RECEIVED:
			s->params.event(u, BP_EVENT_NICKNAME, 0, event->server_nickname);
			break;
		default:
			break;
	}
}

static bool session_video(uint8_t *buf, size_t size, int32_t frames_lost, bool recovered, void *user)
{
	(void)recovered;
	BPSession *s = user;
	// Read here, on the thread that owns the video receiver.
	ChiakiVideoReceiver *receiver = s->session.stream_connection.video_receiver;
	if(receiver)
	{
		s->frames_lost = receiver->frames_lost_total;
		if(receiver->profile_cur >= 0 && (size_t)receiver->profile_cur < receiver->profiles_count)
		{
			s->width = (int32_t)receiver->profiles[receiver->profile_cur].width;
			s->height = (int32_t)receiver->profiles[receiver->profile_cur].height;
		}
	}
	bool used = s->params.video ? s->params.video(s->params.user, buf, size, frames_lost) : true;
	if(s->pictures_since_idr_request < 60)
		s->pictures_since_idr_request++;
	else if(!used)
	{
		// The app decodes after this returns, so a failure shows up one picture late and
		// the pictures after it may depend on the bad one: ask for a fresh start.
		chiaki_session_request_idr(&s->session);
		s->pictures_since_idr_request = 0;
	}
	return used;
}

static void session_audio_format(uint32_t channels, uint32_t rate, void *user)
{
	BPSession *s = user;
	if(s->params.audio_format)
		s->params.audio_format(s->params.user, channels, rate);
}

static void session_audio(int16_t *buf, size_t frames, void *user)
{
	BPSession *s = user;
	if(s->params.audio)
		s->params.audio(s->params.user, buf, frames);
}

static ChiakiVideoResolutionPreset resolution_preset(int height)
{
	switch(height)
	{
		case 360: return CHIAKI_VIDEO_RESOLUTION_PRESET_360p;
		case 540: return CHIAKI_VIDEO_RESOLUTION_PRESET_540p;
		case 720: return CHIAKI_VIDEO_RESOLUTION_PRESET_720p;
		default: return CHIAKI_VIDEO_RESOLUTION_PRESET_1080p;
	}
}

int bp_session_start(const BPConnectParams *params, BPSession **out)
{
	*out = NULL;
	if(!params || !params->host || !params->host[0])
		return CHIAKI_ERR_INVALID_DATA;

	BPSession *s = calloc(1, sizeof(BPSession));
	if(!s)
		return CHIAKI_ERR_MEMORY;
	s->params = *params;
	s->params.host = NULL; // chiaki resolves it during init; do not keep the caller's pointer
	chiaki_log_init(&s->log, CHIAKI_LOG_INFO | CHIAKI_LOG_WARNING | CHIAKI_LOG_ERROR, session_log, s);

	ChiakiConnectInfo info;
	memset(&info, 0, sizeof(info));
	info.ps5 = true;
	info.host = params->host;
	memcpy(info.regist_key, params->regist_key, sizeof(info.regist_key));
	memcpy(info.morning, params->rp_key, sizeof(info.morning));
	chiaki_connect_video_profile_preset(&info.video_profile, resolution_preset(params->height),
		params->fps == 30 ? CHIAKI_VIDEO_FPS_PRESET_30 : CHIAKI_VIDEO_FPS_PRESET_60);
	if(params->bitrate_kbps)
		info.video_profile.bitrate = params->bitrate_kbps;
	if(!params->hevc)
		info.video_profile.codec = CHIAKI_CODEC_H264;
	else
		info.video_profile.codec = params->hdr ? CHIAKI_CODEC_H265_HDR : CHIAKI_CODEC_H265;
	info.video_profile_auto_downgrade = true;
	info.packet_loss_max = 0.05;
	info.enable_idr_on_fec_failure = true;

	chiaki_opus_decoder_init(&s->opus, &s->log);
	chiaki_opus_decoder_set_cb(&s->opus, session_audio_format, session_audio, s);

	// On failure chiaki_session_init cleans up after itself.
	ChiakiErrorCode err = chiaki_session_init(&s->session, &info, &s->log);
	if(err != CHIAKI_ERR_SUCCESS)
	{
		chiaki_opus_decoder_fini(&s->opus);
		free(s);
		return (int)err;
	}

	chiaki_session_set_event_cb(&s->session, session_event, s);
	chiaki_session_set_video_sample_cb(&s->session, session_video, s);
	ChiakiAudioSink sink;
	chiaki_opus_decoder_get_sink(&s->opus, &sink);
	chiaki_session_set_audio_sink(&s->session, &sink);

	err = chiaki_session_start(&s->session);
	if(err != CHIAKI_ERR_SUCCESS)
	{
		chiaki_session_fini(&s->session);
		chiaki_opus_decoder_fini(&s->opus);
		free(s);
		return (int)err;
	}

	*out = s;
	return CHIAKI_ERR_SUCCESS;
}

void bp_session_free(BPSession *s)
{
	if(!s)
		return;
	chiaki_session_stop(&s->session);
	chiaki_session_join(&s->session);
	chiaki_session_fini(&s->session);
	chiaki_opus_decoder_fini(&s->opus);
	free(s);
}

int bp_session_set_controller(BPSession *s, uint32_t buttons, uint8_t l2, uint8_t r2,
	int16_t left_x, int16_t left_y, int16_t right_x, int16_t right_y)
{
	if(!s)
		return CHIAKI_ERR_UNINITIALIZED;
	ChiakiControllerState state;
	chiaki_controller_state_set_idle(&state);
	state.buttons = buttons;
	state.l2_state = l2;
	state.r2_state = r2;
	state.left_x = left_x;
	state.left_y = left_y;
	state.right_x = right_x;
	state.right_y = right_y;
	return (int)chiaki_session_set_controller_state(&s->session, &state);
}

int bp_session_set_login_pin(BPSession *s, const char *pin)
{
	if(!s || !pin || !pin[0])
		return CHIAKI_ERR_INVALID_DATA;
	return (int)chiaki_session_set_login_pin(&s->session, (const uint8_t *)pin, strlen(pin));
}

void bp_session_stats(BPSession *s, BPStats *out)
{
	memset(out, 0, sizeof(*out));
	if(!s)
		return;
	// Written by chiaki's threads; stale values are fine, they are only shown.
	out->mbps = s->session.stream_connection.measured_bitrate;
	out->packet_loss = s->session.stream_connection.congestion_control.packet_loss;
	out->frames_lost = s->frames_lost;
	out->width = s->width;
	out->height = s->height;
}

int bp_session_rest_mode(BPSession *s)
{
	return s ? (int)chiaki_session_goto_bed(&s->session) : CHIAKI_ERR_UNINITIALIZED;
}

// ---- registration ----

static void regist_log(ChiakiLogLevel level, const char *msg, void *user)
{
	BPRegist *r = user;
	if(r->log_fn)
		r->log_fn(r->user, (int)level, msg);
}

static void regist_event(ChiakiRegistEvent *event, void *user)
{
	BPRegist *r = user;
	if(event->type != CHIAKI_REGIST_EVENT_TYPE_FINISHED_SUCCESS || !event->registered_host)
	{
		r->callback(r->user, false, NULL);
		return;
	}
	const ChiakiRegisteredHost *host = event->registered_host;
	BPRegisteredHost result;
	memset(&result, 0, sizeof(result));
	memcpy(result.nickname, host->server_nickname, sizeof(host->server_nickname));
	memcpy(result.mac, host->server_mac, sizeof(result.mac));
	memcpy(result.regist_key, host->rp_regist_key, sizeof(result.regist_key));
	memcpy(result.rp_key, host->rp_key, sizeof(result.rp_key));
	r->callback(r->user, true, &result);
}

int bp_regist_start(const char *host, const char *account_id_base64, uint32_t pin,
	void *user, BPRegistFn callback, BPLogFn log, BPRegist **out)
{
	*out = NULL;
	if(!host || !host[0] || !callback)
		return CHIAKI_ERR_INVALID_DATA;

	ChiakiRegistInfo info;
	memset(&info, 0, sizeof(info));
	info.target = CHIAKI_TARGET_PS5_1;
	info.host = host;
	info.broadcast = false; // iOS needs a special entitlement for broadcast
	info.pin = pin;
	if(!bp_parse_account_id(account_id_base64, info.psn_account_id))
		return CHIAKI_ERR_INVALID_DATA;

	BPRegist *r = calloc(1, sizeof(BPRegist));
	if(!r)
		return CHIAKI_ERR_MEMORY;
	r->user = user;
	r->callback = callback;
	r->log_fn = log;
	chiaki_log_init(&r->log, CHIAKI_LOG_INFO | CHIAKI_LOG_WARNING | CHIAKI_LOG_ERROR, regist_log, r);

	ChiakiErrorCode err = chiaki_regist_start(&r->regist, &r->log, &info, regist_event, r);
	if(err != CHIAKI_ERR_SUCCESS)
	{
		free(r);
		return (int)err;
	}
	*out = r;
	return CHIAKI_ERR_SUCCESS;
}

void bp_regist_free(BPRegist *r)
{
	if(!r)
		return;
	chiaki_regist_stop(&r->regist);
	chiaki_regist_fini(&r->regist);
	free(r);
}

// ---- wake ----

int bp_wake(const char *host, const uint8_t regist_key[16])
{
	char key[17];
	memcpy(key, regist_key, 16);
	key[16] = '\0';
	char *end = NULL;
	uint64_t credential = (uint64_t)strtoull(key, &end, 16);
	if(end == key || *end != '\0')
		return CHIAKI_ERR_INVALID_DATA;

	ChiakiLog log;
	chiaki_log_init(&log, 0, NULL, NULL);
	return (int)chiaki_discovery_wakeup(&log, NULL, host, credential, true);
}
