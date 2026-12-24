#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <assert.h>
#define WINIOS_RING_SIZE 256
#define WINIOS_EV_MOUSE 0
#define WINIOS_EV_KEY   1
#define WINIOS_EV_TEXT  2
#define KEYEVENTF_KEYUP 0x0002
typedef struct {
    unsigned int type;       /* WINIOS_EV_MOUSE / WINIOS_EV_KEY */
    int x, y;                /* mouse: coords; key: x = virtual-key code */
    unsigned int flags;      /* mouse: MOUSEEVENTF_*; key: KEYEVENTF_* */
    unsigned int data;       /* mouse: mouseData (wheel delta) */
} winios_input_event_t;

static struct {
    winios_input_event_t buf[WINIOS_RING_SIZE];
    unsigned int head;       /* producer cursor (Swift side) */
    unsigned int tail;       /* consumer cursor (Wine drain) */
    pthread_mutex_t lock;
} g_input_q = { .lock = PTHREAD_MUTEX_INITIALIZER };

/* input-queue-keep-ups (R-W2): when the 256-entry ring is full the NEWEST event used
 * to be dropped (the old comment said "oldest"), so a button-up or key-up arriving while
 * Wine's message loop was stalled (shader compile, loading) was lost = stuck button.
 * Now a full ring makes room for an up by discarding the OLDEST pure mouse move; moves
 * and downs still drop when full. Off: MADEIRA_QUEUE_KEEP_UPS=0. */
static int winios_ev_is_pure_move(const winios_input_event_t *e) {
    /* no button down/up (0x2..0x100), wheel (0x800) or hwheel (0x1000) bits */
    return e->type == WINIOS_EV_MOUSE && (e->flags & 0x19FEu) == 0;
}
static int winios_ev_is_up(unsigned int type, unsigned int flags) {
    if (type == WINIOS_EV_KEY) return (flags & KEYEVENTF_KEYUP) != 0;
    if (type == WINIOS_EV_MOUSE) return (flags & (0x4u | 0x10u | 0x40u | 0x100u)) != 0; /* L/R/M/X up */
    return 0;
}
static void winios_q_push_ev(unsigned int type, int x, int y, unsigned int flags, unsigned int data) {
    static int keep = -1;
    static unsigned dropped_logged;
    if (keep < 0) { const char *k = getenv("MADEIRA_QUEUE_KEEP_UPS"); keep = !(k && k[0] == '0'); }
    pthread_mutex_lock(&g_input_q.lock);
    unsigned int next = (g_input_q.head + 1) % WINIOS_RING_SIZE;
    if (next == g_input_q.tail && keep && winios_ev_is_up(type, flags)) {
        /* full: discard the oldest pure move to make room for this up */
        unsigned int i = g_input_q.tail;
        while (i != g_input_q.head && !winios_ev_is_pure_move(&g_input_q.buf[i])) i = (i + 1) % WINIOS_RING_SIZE;
        if (i == g_input_q.head) {
            /* no move to drop: lose the oldest event of any kind rather than the up */
            g_input_q.tail = (g_input_q.tail + 1) % WINIOS_RING_SIZE;
        } else {
            for (unsigned int j = i; ; j = (j + 1) % WINIOS_RING_SIZE) {
                unsigned int n = (j + 1) % WINIOS_RING_SIZE;
                if (n == g_input_q.head) break;
                g_input_q.buf[j] = g_input_q.buf[n];
            }
            g_input_q.head = (g_input_q.head + WINIOS_RING_SIZE - 1) % WINIOS_RING_SIZE;
        }
        if (dropped_logged < 5) {
            dropped_logged++;
            fprintf(stderr, "[input-queue] ring full, kept up (type=%u flags=0x%x) by dropping an older event\n", type, flags);
        }
        next = (g_input_q.head + 1) % WINIOS_RING_SIZE;
    }
    if (next != g_input_q.tail) {
        g_input_q.buf[g_input_q.head] = (winios_input_event_t){type, x, y, flags, data};
        g_input_q.head = next;
    } else if (dropped_logged < 5) {
        dropped_logged++;
        fprintf(stderr, "[input-queue] ring full, dropped new event (type=%u flags=0x%x)\n", type, flags);
    }
    pthread_mutex_unlock(&g_input_q.lock);
}


int main(){
 for(int i=0;i<255;i++) winios_q_push_ev(0,i,0,0x8001,0);           /* fill with moves */
 unsigned h=g_input_q.head,t=g_input_q.tail; assert(((h+1)%256)==t);
 winios_q_push_ev(0,9,9,0x8001,0);                                   /* move dropped */
 assert(g_input_q.head==h);
 winios_q_push_ev(0,5,5,0x4,0);                                      /* LEFTUP kept */
 assert(g_input_q.head==h);                                          /* count unchanged: one move removed, up added */
 unsigned last=(g_input_q.head+255)%256; assert(g_input_q.buf[last].flags==0x4);
 assert(g_input_q.buf[g_input_q.tail].x==1);                         /* oldest move (x=0) removed */
 /* order preserved */
 winios_q_push_ev(1,0x41,0,KEYEVENTF_KEYUP,0); last=(g_input_q.head+255)%256; assert(g_input_q.buf[last].type==1);
 puts("ok"); return 0;}
