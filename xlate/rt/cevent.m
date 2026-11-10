// Carbon events: event objects with their parameters, the main queue the
// program posts its own events to, and the handlers installed on the
// application's and the windows' targets. The classic event loop
// (WaitNextEvent, GetNextEvent) dispatches what was posted, as Carbon's does.
#import <AppKit/AppKit.h>
#include "ppcrt.h"
#include "qd.h"
#include "win.h"

enum { MAXEV = 1024, MAXH = 256 };

typedef struct {
	uint32_t name, type;
	uint32_t size;
	uint8_t *data;
} Param;

typedef struct {
	uint32_t cls, kind, flags;
	double when;
	int refs;
	Param *p;
	int np;
} CEvent;

typedef struct {
	uint32_t target, upp, user, ref;
	uint32_t *types;   // class, kind pairs
	int ntypes;
} CHandler;

static CEvent *evs[MAXEV];
static CHandler hs[MAXH];
static int nhs;
static uint32_t queue[MAXEV];
static int qhead, qtail;
static int depth;

// an EventRef is 'CEvt' and an index
static uint32_t ev_tok(int i)
{
	uint32_t t = gcalloc(8);
	ST32(t, 'CEvt');
	ST32(t + 4, (uint32_t)i);
	return t;
}
static CEvent *ev_of(uint32_t t) { return t && LD32(t) == 'CEvt' && LD32(t + 4) < MAXEV ? evs[LD32(t + 4)] : NULL; }

uint32_t cev_new(uint32_t cls, uint32_t kind)
{
	for (int i = 1; i < MAXEV; i++)
		if (!evs[i]) {
			evs[i] = calloc(1, sizeof(CEvent));
			evs[i]->cls = cls;
			evs[i]->kind = kind;
			evs[i]->refs = 1;
			evs[i]->when = NSProcessInfo.processInfo.systemUptime;
			return ev_tok(i);
		}
	ppc_log("Carbon events: no room for another event");
	return 0;
}

static void ev_release(uint32_t t)
{
	CEvent *e = ev_of(t);
	if (!e || --e->refs > 0)
		return;
	for (int i = 0; i < e->np; i++)
		free(e->p[i].data);
	free(e->p);
	evs[LD32(t + 4)] = NULL;
	free(e);
	ST32(t, 0);
	gfree(t);
}

void cev_set_param(uint32_t t, uint32_t name, uint32_t type, uint32_t size, const void *data)
{
	CEvent *e = ev_of(t);
	if (!e)
		return;
	Param *p = NULL;
	for (int i = 0; i < e->np; i++)
		if (e->p[i].name == name)
			p = &e->p[i];
	if (!p) {
		e->p = realloc(e->p, sizeof(Param) * (size_t)(e->np + 1));
		p = &e->p[e->np++];
		p->name = name;
		p->data = NULL;
	}
	p->type = type;
	p->size = size;
	free(p->data);
	p->data = malloc(size ? size : 1);
	memcpy(p->data, data, size);
}

static void sh_CreateEvent(PPC *c)
{
	// CreateEvent(alloc, class, kind, EventTime when (f1; r6, r7), EventAttributes flags, EventRef *)
	uint32_t t = cev_new(A(1), A(2));
	CEvent *e = ev_of(t);
	if (e) {
		if (c->f[1].d > 0)
			e->when = c->f[1].d;
		e->flags = A(5);
	}
	ST32(A(6), t);
	RET(t ? 0 : -108);
}

static void sh_RetainEvent(PPC *c)
{
	CEvent *e = ev_of(A(0));
	if (e)
		e->refs++;
	RET(A(0));
}
static void sh_ReleaseEvent(PPC *c) { ev_release(A(0)); }
static void sh_GetEventClass(PPC *c) { CEvent *e = ev_of(A(0)); RET(e ? e->cls : 0); }
static void sh_GetEventKind(PPC *c) { CEvent *e = ev_of(A(0)); RET(e ? e->kind : 0); }
static void sh_GetEventTime(PPC *c) { CEvent *e = ev_of(A(0)); c->f[1].d = e ? e->when : 0; }

static void sh_SetEventParameter(PPC *c)
{
	// SetEventParameter(event, name, type, size, const void *data)
	if (!ev_of(A(0))) {
		RET(-50);
		return;
	}
	cev_set_param(A(0), A(1), A(2), A(3), G(A(4)));
	RET(0);
}

static void sh_GetEventParameter(PPC *c)
{
	// GetEventParameter(event, name, desiredType, EventParamType *actual, bufferSize, UInt32 *actualSize, void *data)
	CEvent *e = ev_of(A(0));
	if (!e) {
		RET(-9870);   // eventParameterNotFoundErr
		return;
	}
	for (int i = 0; i < e->np; i++) {
		Param *p = &e->p[i];
		if (p->name != A(1))
			continue;
		if (A(3))
			ST32(A(3), p->type);
		if (A(5))
			ST32(A(5), p->size);
		if (A(6)) {
			uint32_t n = p->size < A(4) ? p->size : A(4);
			memcpy(G(A(6)), p->data, n);
		}
		RET(0);
		return;
	}
	RET(-9870);
}

// ---- handlers -------------------------------------------------------------------------------------

static void sh_InstallEventHandler(PPC *c)
{
	// InstallEventHandler(target, handler, numTypes, const EventTypeSpec *list, userData, EventHandlerRef *)
	if (nhs >= MAXH) {
		RET(-108);
		return;
	}
	CHandler *h = &hs[nhs++];
	h->target = A(0);
	h->upp = A(1);
	h->user = A(4);
	h->ntypes = (int)A(2);
	h->types = malloc(sizeof(uint32_t) * 2 * (size_t)(h->ntypes + 1));
	for (int i = 0; i < h->ntypes; i++) {
		h->types[2 * i] = LD32(A(3) + 8 * (uint32_t)i);
		h->types[2 * i + 1] = LD32(A(3) + 8 * (uint32_t)i + 4);
		if (ppc_verbose)
			ppc_log("InstallEventHandler: target %08x class '%.4s' kind %u", A(0),
				(char *)&(uint32_t){__builtin_bswap32(h->types[2 * i])}, h->types[2 * i + 1]);
	}
	h->ref = gcalloc(8);
	ST32(h->ref, 'CEvH');
	if (A(5))
		ST32(A(5), h->ref);
	RET(0);
}

static void sh_AddEventTypesToHandler(PPC *c)
{
	// (EventHandlerRef, numTypes, const EventTypeSpec *)
	for (int k = 0; k < nhs; k++)
		if (hs[k].ref == A(0)) {
			CHandler *h = &hs[k];
			h->types = realloc(h->types, sizeof(uint32_t) * 2 * (size_t)(h->ntypes + (int)A(1) + 1));
			for (uint32_t i = 0; i < A(1); i++) {
				h->types[2 * h->ntypes] = LD32(A(2) + 8 * i);
				h->types[2 * h->ntypes + 1] = LD32(A(2) + 8 * i + 4);
				h->ntypes++;
			}
		}
	RET(0);
}

static void sh_RemoveEventHandler(PPC *c)
{
	for (int k = 0; k < nhs; k++)
		if (hs[k].ref == A(0)) {
			free(hs[k].types);
			gfree(hs[k].ref);
			hs[k] = hs[--nhs];
			break;
		}
	RET(0);
}

static void sh_CallNextEventHandler(PPC *c) { RET(-9874); }   // eventNotHandledErr

static int wants(CHandler *h, CEvent *e)
{
	for (int i = 0; i < h->ntypes; i++)
		if (h->types[2 * i] == e->cls && h->types[2 * i + 1] == e->kind)
			return 1;
	return 0;
}

// sends an event to the handlers on a target (0: any target, the application's last), the most recently
// installed first, until one handles it; returns the result (eventNotHandledErr if none did)
int32_t cev_send(uint32_t ev, uint32_t target)
{
	CEvent *e = ev_of(ev);
	if (!e)
		return -9874;
	static uint32_t callref;
	if (!callref)
		callref = gcalloc(8);
	for (int pass = 0; pass < 2; pass++)
		for (int k = nhs - 1; k >= 0; k--) {
			CHandler *h = &hs[k];
			int app = h->target == 2;
			if (target ? h->target != target : (pass == 0 ? app : !app))
				continue;
			if (!wants(h, e))
				continue;
			int32_t r = (int32_t)ppc_cb3(h->upp, callref, ev, h->user);
			if (ppc_verbose > 1 && e->cls != 'mous')
				ppc_log("Carbon event '%.4s' %u to handler %08x: %d", (char *)&(uint32_t){__builtin_bswap32(e->cls)}, e->kind, h->upp, r);
			if (r != -9874)
				return r;
		}
	return -9874;
}

static void sh_SendEventToEventTarget(PPC *c) { RET((uint32_t)cev_send(A(0), A(1))); }

// ---- the main queue ---------------------------------------------------------------------------------

static void sh_PostEventToQueue(PPC *c)
{
	// PostEventToQueue(queue, event, priority)
	CEvent *e = ev_of(A(1));
	if (!e) {
		RET(-50);
		return;
	}
	int n = (qtail + 1) % MAXEV;
	if (n == qhead) {
		RET(-9860);   // eventAlreadyPostedErr: as near as there is to "queue full"
		return;
	}
	e->refs++;
	queue[qtail] = A(1);
	qtail = n;
	RET(0);
}

// the posted events, each to its handlers (from the classic event loop)
void cev_dispatch(void)
{
	if (depth > 4)
		return;
	depth++;
	int guard = 0;
	if (ppc_verbose > 1 && qhead != qtail)
		ppc_log("cev_dispatch: %d queued", (qtail - qhead + MAXEV) % MAXEV);
	while (qhead != qtail && guard++ < 64) {
		uint32_t ev = queue[qhead];
		qhead = (qhead + 1) % MAXEV;
		cev_send(ev, 0);
		ev_release(ev);
	}
	depth--;
}

int cev_pending(void) { return qhead != qtail; }

// ---- the mouse: moved and dragged events, as the window server would send them ------------------------

// mouse events as Carbon events (kEventParamMouseLocation 'mloc' typeQDPoint, kEventParamKeyModifiers 'kmod')
static uint32_t mouse_event(uint32_t kind, QPoint p, QPoint delta)
{
	uint32_t ev = cev_new('mous', kind);
	uint8_t pt[4] = {(uint8_t)(p.v >> 8), (uint8_t)p.v, (uint8_t)(p.h >> 8), (uint8_t)p.h};
	cev_set_param(ev, 'mloc', 'QDpt', 4, pt);
	uint8_t d[4] = {(uint8_t)(delta.v >> 8), (uint8_t)delta.v, (uint8_t)(delta.h >> 8), (uint8_t)delta.h};
	cev_set_param(ev, 'mdta', 'QDpt', 4, d);
	uint32_t m = ev_modifiers();
	uint8_t mb[4] = {(uint8_t)(m >> 24), (uint8_t)(m >> 16), (uint8_t)(m >> 8), (uint8_t)m};
	cev_set_param(ev, 'kmod', 'magn', 4, mb);
	uint8_t btn[2] = {0, 1};
	cev_set_param(ev, 'mbtn', 'mbtn', 2, btn);
	return ev;
}

// from the event loop: a mouse that moved since the last look goes to the mouse-moved (or -dragged) handlers
void cev_mouse_poll(void)
{
	static QPoint last = {-32768, -32768};
	if (depth)
		return;
	QPoint p = ev_mouse_global();
	if (p.h == last.h && p.v == last.v)
		return;
	QPoint d = {(int16_t)(last.v == -32768 ? 0 : p.v - last.v), (int16_t)(last.h == -32768 ? 0 : p.h - last.h)};
	last = p;
	int any = 0;
	uint32_t kind = ev_button_down() ? 6 : 5;   // kEventMouseDragged, kEventMouseMoved
	for (int k = 0; k < nhs && !any; k++)
		for (int i = 0; i < hs[k].ntypes; i++)
			if (hs[k].types[2 * i] == 'mous' && hs[k].types[2 * i + 1] == kind)
				any = 1;
	if (!any)
		return;
	depth++;
	uint32_t ev = mouse_event(kind, p, d);
	cev_send(ev, 0);
	ev_release(ev);
	depth--;
}

// ConvertEventRefToEventRecord(EventRef, EventRecord *): mouse and keyboard events have classic forms
static void sh_ConvertEventRefToEventRecord(PPC *c)
{
	CEvent *e = ev_of(A(0));
	uint32_t r = A(1);
	if (!e || !r) {
		RET(0);
		return;
	}
	uint16_t what = 0;
	uint32_t msg = 0;
	if (e->cls == 'mous') {
		switch (e->kind) {
		case 1: what = 1; break;   // mouseDown
		case 2: what = 2; break;   // mouseUp
		case 5: case 6: what = 15; msg = 0xFA000000; break;   // osEvt, mouseMovedMessage
		default: break;
		}
	}
	if (!what) {
		RET(0);
		return;
	}
	QPoint p = ev_mouse_global();
	uint32_t m = ev_modifiers();
	for (int i = 0; i < e->np; i++) {
		if (e->p[i].name == 'mloc' && e->p[i].size >= 4) {
			p.v = (int16_t)(e->p[i].data[0] << 8 | e->p[i].data[1]);
			p.h = (int16_t)(e->p[i].data[2] << 8 | e->p[i].data[3]);
		} else if (e->p[i].name == 'kmod' && e->p[i].size >= 4)
			m = (uint32_t)e->p[i].data[2] << 8 | e->p[i].data[3];
	}
	ST16(r, what);
	ST32(r + 2, msg);
	ST32(r + 6, SHIM_CALL("TickCount", 0));
	ST16(r + 10, (uint16_t)p.v);
	ST16(r + 12, (uint16_t)p.h);
	ST16(r + 14, (uint16_t)m);
	RET(1);
}

static const ShimDef cev_shims[] = {
	S(ConvertEventRefToEventRecord),
	S(CreateEvent), S(RetainEvent), S(ReleaseEvent), S(GetEventClass), S(GetEventKind), S(GetEventTime),
	S(SetEventParameter), S(GetEventParameter), S(InstallEventHandler), S(AddEventTypesToHandler), S(RemoveEventHandler),
	S(CallNextEventHandler), S(SendEventToEventTarget), S(PostEventToQueue),
};
REGISTER(cev_shims)
