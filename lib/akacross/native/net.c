/* net.dll: HTTP(S) over a static libcurl (Schannel). One worker thread runs
 * a curl multi handle; callers start requests and poll them by id, so Lua
 * needs neither lanes nor ffi callbacks. Paths are ANSI, like io.open. */
#define WIN32_LEAN_AND_MEAN
#define CURL_STATICLIB
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <curl/curl.h>

#define NET_API __declspec(dllexport)
#define NET_VERSION 1

enum { ST_QUEUED, ST_RUNNING, ST_WAITING, ST_DONE, ST_FAILED, ST_RESOLVING };
enum { NET_PENDING = 0, NET_OK = 1, NET_ERROR = 2 };
/* ANY_STATUS: every HTTP answer is a result (its body kept), not only 2xx */
enum { FLAG_INSECURE = 1, FLAG_ANY_STATUS = 2 };

typedef struct {
    int state;               /* NET_PENDING, NET_OK, NET_ERROR */
    int http_code;
    int curl_code;
    int attempts;
    long long downloaded;
    long long total;         /* -1 when unknown */
    char error[256];
} net_status;

typedef struct Req {
    struct Req *next;
    int id, st, flags;
    int timeout, max_redirects, max_retries, retry_delay_ms;
    char *method, *url, *headers, *user_agent, *out_path;
    char *body; long body_len;
    CURL *easy;
    struct curl_slist *slist;
    HANDLE file;
    char *buf; size_t len, cap;
    DWORD retry_at, done_at;
    int freed;               /* the caller let go; drop it when it stops */
    net_status s;
} Req;

static CRITICAL_SECTION lock;
static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
static Req *reqs;
static int next_id = 1;
static CURLM *multi;
static HANDLE worker;
static int global_ok;

static char *dupn(const char *s, size_t n) {
    char *d = (char *)malloc(n + 1);
    if (d) { if (n) memcpy(d, s, n); d[n] = 0; }
    return d;
}
static char *sdup(const char *s) { return s ? dupn(s, strlen(s)) : NULL; }

static Req *find(int id) {
    for (Req *r = reqs; r; r = r->next) if (r->id == id) return r;
    return NULL;
}

static void close_output(Req *r) {
    if (r->file != INVALID_HANDLE_VALUE) { CloseHandle(r->file); r->file = INVALID_HANDLE_VALUE; }
}

static void release(Req *r) {
    if (r->easy) { curl_multi_remove_handle(multi, r->easy); curl_easy_cleanup(r->easy); }
    if (r->slist) curl_slist_free_all(r->slist);
    close_output(r);
    free(r->method); free(r->url); free(r->headers); free(r->user_agent);
    free(r->out_path); free(r->body); free(r->buf);
    free(r);
}

/* Runs on the worker; takes the lock only to publish progress. */
static size_t on_write(char *data, size_t size, size_t n, void *ud) {
    Req *r = (Req *)ud;
    size_t bytes = size * n;
    if (r->file != INVALID_HANDLE_VALUE) {
        DWORD wrote = 0;
        if (!WriteFile(r->file, data, (DWORD)bytes, &wrote, NULL) || wrote != bytes) return 0;
    } else {
        if (r->len + bytes + 1 > r->cap) {
            size_t cap = r->cap ? r->cap * 2 : 16384;
            while (cap < r->len + bytes + 1) cap *= 2;
            char *nb = (char *)realloc(r->buf, cap);
            if (!nb) return 0;
            r->buf = nb; r->cap = cap;
        }
        memcpy(r->buf + r->len, data, bytes);
        r->len += bytes;
    }
    curl_off_t total = -1;
    curl_easy_getinfo(r->easy, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &total);
    EnterCriticalSection(&lock);
    r->s.downloaded += (long long)bytes;
    r->s.total = (long long)total;
    LeaveCriticalSection(&lock);
    return bytes;
}

static void fail(Req *r, int curl_code, const char *msg) {
    r->st = ST_FAILED;
    r->s.state = NET_ERROR;
    r->s.curl_code = curl_code;
    snprintf(r->s.error, sizeof(r->s.error), "%s", msg);
    r->done_at = GetTickCount();
}

/* Called with the lock held. */
static void begin(Req *r) {
    r->s.attempts++;
    r->s.downloaded = 0; r->s.total = -1;
    r->len = 0;
    if (r->out_path) {
        close_output(r);
        r->file = CreateFileA(r->out_path, GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, NULL);
        if (r->file == INVALID_HANDLE_VALUE) {
            char msg[64]; snprintf(msg, sizeof(msg), "File Open Error: %lu", GetLastError());
            fail(r, 0, msg); return;
        }
    }
    CURL *e = r->easy;
    if (!e) {
        e = r->easy = curl_easy_init();
        if (!e) { fail(r, CURLE_FAILED_INIT, "curl_easy_init failed"); return; }
        curl_easy_setopt(e, CURLOPT_URL, r->url);
        curl_easy_setopt(e, CURLOPT_PROTOCOLS_STR, "http,https");
        curl_easy_setopt(e, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
        curl_easy_setopt(e, CURLOPT_FOLLOWLOCATION, 1L);
        curl_easy_setopt(e, CURLOPT_MAXREDIRS, (long)r->max_redirects);
        curl_easy_setopt(e, CURLOPT_CONNECTTIMEOUT, (long)r->timeout);
        /* a stalled transfer: under 1 byte/s for `timeout` seconds */
        curl_easy_setopt(e, CURLOPT_LOW_SPEED_LIMIT, 1L);
        curl_easy_setopt(e, CURLOPT_LOW_SPEED_TIME, (long)r->timeout);
        curl_easy_setopt(e, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, on_write);
        curl_easy_setopt(e, CURLOPT_WRITEDATA, r);
        curl_easy_setopt(e, CURLOPT_PRIVATE, r);
        curl_easy_setopt(e, CURLOPT_SSL_OPTIONS, (long)CURLSSLOPT_REVOKE_BEST_EFFORT);
        if (r->flags & FLAG_INSECURE) {
            curl_easy_setopt(e, CURLOPT_SSL_VERIFYPEER, 0L);
            curl_easy_setopt(e, CURLOPT_SSL_VERIFYHOST, 0L);
        }
        if (r->user_agent) curl_easy_setopt(e, CURLOPT_USERAGENT, r->user_agent);
        if (r->headers) {
            char *p = r->headers;
            while (*p) {
                char *end = strchr(p, '\n');
                size_t n = end ? (size_t)(end - p) : strlen(p);
                if (n && p[n - 1] == '\r') n--;
                if (n) { char *line = dupn(p, n); r->slist = curl_slist_append(r->slist, line); free(line); }
                if (!end) break;
                p = end + 1;
            }
            curl_easy_setopt(e, CURLOPT_HTTPHEADER, r->slist);
        }
        if (r->body) {
            curl_easy_setopt(e, CURLOPT_POSTFIELDS, r->body);
            curl_easy_setopt(e, CURLOPT_POSTFIELDSIZE, r->body_len);
        }
        if (r->method && strcmp(r->method, "GET") && strcmp(r->method, "POST"))
            curl_easy_setopt(e, CURLOPT_CUSTOMREQUEST, r->method);
        else if (r->method && !strcmp(r->method, "POST") && !r->body) {
            curl_easy_setopt(e, CURLOPT_POST, 1L);
            curl_easy_setopt(e, CURLOPT_POSTFIELDSIZE, 0L);
        }
    } else {
        curl_multi_remove_handle(multi, e);
    }
    r->st = ST_RUNNING;
    curl_multi_add_handle(multi, e);
}

/* Called with the lock held when a transfer ends. */
static void finished(Req *r, CURLcode rc) {
    long code = 0;
    curl_easy_getinfo(r->easy, CURLINFO_RESPONSE_CODE, &code);
    curl_multi_remove_handle(multi, r->easy);
    close_output(r);
    r->s.http_code = (int)code;
    r->s.curl_code = (int)rc;
    int ok = rc == CURLE_OK && ((code >= 200 && code < 300) || ((r->flags & FLAG_ANY_STATUS) && code > 0));
    if (ok) {
        r->st = ST_DONE;
        r->s.state = NET_OK;
        if (r->s.total < 0) r->s.total = r->s.downloaded;
        r->done_at = GetTickCount();
        return;
    }
    /* network errors and 5xx retry; a 4xx is definitive */
    int retry = (rc != CURLE_OK || code >= 500) && r->s.attempts < r->max_retries && !r->freed
                && rc != CURLE_WRITE_ERROR && rc != CURLE_URL_MALFORMAT && rc != CURLE_UNSUPPORTED_PROTOCOL;
    if (retry) {
        r->st = ST_WAITING;
        r->retry_at = GetTickCount() + (DWORD)r->retry_delay_ms;
        return;
    }
    char msg[256];
    if (rc != CURLE_OK) snprintf(msg, sizeof(msg), "%s", curl_easy_strerror(rc));
    else snprintf(msg, sizeof(msg), "HTTP Error: %ld", code);
    fail(r, (int)rc, msg);
    r->s.http_code = (int)code;
    if (r->out_path) DeleteFileA(r->out_path);
}

static DWORD WINAPI run(LPVOID unused) {
    (void)unused;
    for (;;) {
        int wait_ms = 1000;
        EnterCriticalSection(&lock);
        DWORD now = GetTickCount();
        Req **link = &reqs;
        while (*link) {
            Req *r = *link;
            if (r->st == ST_RESOLVING) { link = &r->next; continue; }
            if (r->st == ST_QUEUED) begin(r);
            else if (r->st == ST_WAITING) {
                int left = (int)(r->retry_at - now);
                if (left <= 0) begin(r);
                else if (left < wait_ms) wait_ms = left;
            }
            /* a request the caller freed goes once it is not in flight; an
             * unclaimed finished one goes after ten minutes (its script died) */
            int over = r->st == ST_DONE || r->st == ST_FAILED;
            if ((r->freed && r->st != ST_RUNNING) || (over && now - r->done_at > 600000)) {
                *link = r->next;
                release(r);
                continue;
            }
            if (r->freed && r->st == ST_RUNNING) {
                curl_multi_remove_handle(multi, r->easy);
                close_output(r);
                if (r->out_path) DeleteFileA(r->out_path);
                r->st = ST_FAILED;
                continue;
            }
            link = &r->next;
        }
        LeaveCriticalSection(&lock);

        int running = 0;
        curl_multi_perform(multi, &running);
        CURLMsg *msg; int left;
        while ((msg = curl_multi_info_read(multi, &left))) {
            if (msg->msg != CURLMSG_DONE) continue;
            Req *r = NULL;
            curl_easy_getinfo(msg->easy_handle, CURLINFO_PRIVATE, (char **)&r);
            CURLcode rc = msg->data.result;
            EnterCriticalSection(&lock);
            if (r) finished(r, rc);
            LeaveCriticalSection(&lock);
        }
        curl_multi_poll(multi, NULL, 0, wait_ms, NULL);
    }
    return 0;
}

static BOOL CALLBACK init(PINIT_ONCE o, PVOID p, PVOID *c) {
    (void)o; (void)p; (void)c;
    InitializeCriticalSection(&lock);
    global_ok = curl_global_init(CURL_GLOBAL_DEFAULT) == CURLE_OK;
    if (!global_ok) return TRUE;
    multi = curl_multi_init();
    if (!multi) { global_ok = 0; return TRUE; }
    /* the worker runs this module's code until the process ends, so the
     * module must outlive every script that loaded it */
    HMODULE self;
    GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                       (LPCSTR)&init, &self);
    worker = CreateThread(NULL, 0, run, NULL, 0, NULL);
    if (!worker) global_ok = 0;
    return TRUE;
}

static int ready(void) {
    InitOnceExecuteOnce(&once, init, NULL, NULL);
    return global_ok;
}

NET_API int net_version(void) { return NET_VERSION; }

NET_API const char *net_curl_version(void) { return curl_version(); }

/* headers: "Name: value" lines split by \n. out_path NULL keeps the body in
 * memory (net_body). Returns an id > 0, or 0 when the worker is unavailable. */
NET_API int net_request(const char *method, const char *url, const char *headers,
                        const char *body, int body_len, const char *out_path,
                        const char *user_agent, int timeout, int max_redirects,
                        int max_retries, int retry_delay_ms, int flags) {
    if (!url || !ready()) return 0;
    Req *r = (Req *)calloc(1, sizeof(Req));
    if (!r) return 0;
    r->file = INVALID_HANDLE_VALUE;
    r->method = sdup(method ? method : "GET");
    r->url = sdup(url);
    r->headers = (headers && *headers) ? sdup(headers) : NULL;
    r->user_agent = (user_agent && *user_agent) ? sdup(user_agent) : NULL;
    r->out_path = (out_path && *out_path) ? sdup(out_path) : NULL;
    if (body && body_len >= 0) { r->body = dupn(body, (size_t)body_len); r->body_len = body_len; }
    r->timeout = timeout > 0 ? timeout : 30;
    r->max_redirects = max_redirects >= 0 ? max_redirects : 5;
    r->max_retries = max_retries > 0 ? max_retries : 1;
    r->retry_delay_ms = retry_delay_ms >= 0 ? retry_delay_ms : 1000;
    r->flags = flags;
    r->s.total = -1;
    r->st = ST_QUEUED;
    EnterCriticalSection(&lock);
    r->id = next_id++;
    if (next_id <= 0) next_id = 1;
    r->next = reqs;
    reqs = r;
    int id = r->id;
    LeaveCriticalSection(&lock);
    curl_multi_wakeup(multi);
    return id;
}

/* getaddrinfo on a thread of its own; the body is the addresses, one a line. */
static DWORD WINAPI resolve_run(LPVOID ud) {
    Req *r = (Req *)ud;
    struct addrinfo hints, *list = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    int rc = getaddrinfo(r->url, NULL, &hints, &list);
    char out[1024]; size_t len = 0; out[0] = 0;
    for (struct addrinfo *a = list; a; a = a->ai_next) {
        char host[64];
        if (getnameinfo(a->ai_addr, (int)a->ai_addrlen, host, sizeof(host), NULL, 0, NI_NUMERICHOST)) continue;
        size_t n = strlen(host);
        if (strstr(out, host) || len + n + 2 > sizeof(out)) continue;
        memcpy(out + len, host, n); len += n; out[len++] = '\n'; out[len] = 0;
    }
    if (list) freeaddrinfo(list);
    EnterCriticalSection(&lock);
    r->buf = dupn(out, len); r->len = len; r->cap = len + 1;
    r->s.attempts = 1;
    r->s.downloaded = r->s.total = (long long)len;
    if (rc == 0 && len) { r->st = ST_DONE; r->s.state = NET_OK; r->done_at = GetTickCount(); }
    else {
        char msg[64]; snprintf(msg, sizeof(msg), "resolve failed: %d", rc);
        fail(r, 0, msg);
    }
    LeaveCriticalSection(&lock);
    curl_multi_wakeup(multi);
    return 0;
}

/* Starts a name lookup polled like a request. Returns an id, or 0. */
NET_API int net_resolve(const char *host) {
    if (!host || !*host || !ready()) return 0;
    Req *r = (Req *)calloc(1, sizeof(Req));
    if (!r) return 0;
    r->file = INVALID_HANDLE_VALUE;
    r->url = sdup(host);
    r->st = ST_RESOLVING;
    r->s.total = -1;
    EnterCriticalSection(&lock);
    r->id = next_id++;
    if (next_id <= 0) next_id = 1;
    r->next = reqs;
    reqs = r;
    int id = r->id;
    HANDLE t = CreateThread(NULL, 0, resolve_run, r, 0, NULL);
    if (t) CloseHandle(t);
    else fail(r, 0, "resolve thread failed");
    LeaveCriticalSection(&lock);
    return id;
}

/* Returns 1 and fills `out`, or 0 for an unknown id. */
NET_API int net_poll(int id, net_status *out) {
    if (!ready() || !out) return 0;
    EnterCriticalSection(&lock);
    Req *r = find(id);
    if (r && !r->freed) *out = r->s;
    LeaveCriticalSection(&lock);
    return r && !r->freed;
}

/* The in-memory body of a finished request, valid until net_free. */
NET_API const char *net_body(int id, int *len) {
    const char *data = NULL; int n = 0;
    if (!ready()) { if (len) *len = 0; return NULL; }
    EnterCriticalSection(&lock);
    Req *r = find(id);
    if (r && !r->freed && r->st == ST_DONE) { data = r->buf ? r->buf : ""; n = (int)r->len; }
    LeaveCriticalSection(&lock);
    if (len) *len = n;
    return data;
}

/* Lets go of a request; a running one is cancelled. */
NET_API void net_free(int id) {
    if (!ready()) return;
    EnterCriticalSection(&lock);
    Req *r = find(id);
    if (r) r->freed = 1;
    LeaveCriticalSection(&lock);
    curl_multi_wakeup(multi);
}

/* Requests still held: started and not freed. */
NET_API int net_active(void) {
    if (!ready()) return 0;
    int n = 0;
    EnterCriticalSection(&lock);
    for (Req *r = reqs; r; r = r->next) if (!r->freed) n++;
    LeaveCriticalSection(&lock);
    return n;
}
