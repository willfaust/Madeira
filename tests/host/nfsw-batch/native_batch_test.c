/* SPDX-License-Identifier: GPL-3.0-or-later
 * Madeira Converter Exception, see LICENSE-EXCEPTION.md.
 * Host-only test. Include dxmt/src/{d3d9shim,d3d9/unix} and
 * dxmt/include/native/{directx,windows} from the complete source tree. */
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "d3d9_unix_glue.h"
#include "d3d9shim_batch.h"

#define OP(name) D3D9OP_Device9Ex_##name
static struct d9b_packet p;
static unsigned long base;
static unsigned calls, fail_at, mutate;
static NTSTATUS fail_status;
static uint32_t seen[D9B_COMMANDS], offsets[D9B_COMMANDS];

unsigned long ios_wow_base(void) { return base; }

static NTSTATUS _d3d9_init(void *args)
{
    struct d3d9_init_params *a = args;
    a->native_hash = D3D9SHIM_API_HASH;
    a->status = fail_at ? D3D9SHIM_INIT_NATIVE_FAILED : D3D9SHIM_INIT_OK;
    return fail_status;
}

static NTSTATUS record(uint32_t op, void *arg, int32_t *ret)
{
    assert(calls < D9B_COMMANDS);
    seen[calls] = op;
    if (op == OP(SetVertexShaderConstantF))
        offsets[calls] = ((struct d3d9_Device9Ex_SetVertexShaderConstantF_params *)arg)->data;
    if (op == OP(SetPixelShaderConstantF))
        offsets[calls] = ((struct d3d9_Device9Ex_SetPixelShaderConstantF_params *)arg)->data;
    if (mutate && !calls) {
        p.count = 0;
        p.commands[1].op = 0;
        p.commands[2].args.SetPixelShaderConstantF.data = 123;
    }
    ++calls;
    *ret = calls == fail_at ? E_FAIL : 0;
    return calls == fail_at ? fail_status : STATUS_SUCCESS;
}
#define STUB(name) static NTSTATUS _d3d9_Device9Ex_##name(void *arg) { \
    return record(OP(name), arg, &((struct d3d9_Device9Ex_##name##_params *)arg)->ret); \
}
D9B_METHODS(STUB)
#undef STUB
#include "d3d9_batch.inc"

static void reset(void)
{
    memset(&p, 0, sizeof(p));
    base = (uintptr_t)&p - 0x13570;
    calls = mutate = fail_at = 0;
    fail_status = STATUS_SUCCESS;
    p.magic = D9B_PACKET;
    p.device = 0x123456789ULL;
    p.count = 1;
    p.commands[0].op = OP(DrawIndexedPrimitive);
    p.commands[0].args.DrawIndexedPrimitive.self = p.device;
    p.commands[0].args.DrawIndexedPrimitive.vertex_count = 3;
    p.commands[0].args.DrawIndexedPrimitive.primitive_count = 1;
    p.commands[0].args.DrawIndexedPrimitive.primitive_type = D3DPT_TRIANGLELIST;
}

static void probe(void)
{
    struct d3d9_init_params good = {D3D9SHIM_API_HASH, D9B_QUERY, D3D9SHIM_API_VERSION,
                                    4, D3D9SHIM_OP_COUNT, 0};
    struct d3d9_init_params a = good;
    base = (uintptr_t)&a - 0x1234;
    assert(d9b_entry(&a) == STATUS_SUCCESS && a.native_hash == D9B_ACK);
#define NO_ACK(field) do { a = good; a.field++; \
    assert(d9b_entry(&a) == STATUS_SUCCESS && a.native_hash == D3D9SHIM_API_HASH); } while (0)
    NO_ACK(api_hash);
    NO_ACK(native_hash);
    NO_ACK(ptr_size);
    NO_ACK(op_count);
    NO_ACK(api_version);
#undef NO_ACK
    a = good;
    fail_at = 1;
    assert(d9b_entry(&a) == STATUS_SUCCESS && a.native_hash == D3D9SHIM_API_HASH);
    a = good;
    fail_at = 0;
    fail_status = STATUS_UNSUCCESSFUL;
    assert(d9b_entry(&a) == STATUS_UNSUCCESSFUL && a.native_hash == D3D9SHIM_API_HASH);
}

static void reject(void)
{
    p.seal = D9B_DONE;
    assert(d9b_entry(&p) == STATUS_INVALID_PARAMETER);
    assert(!p.seal && !calls);
}

void check_receiver(void)
{
    probe();
    assert(d9b_entry(NULL) == STATUS_INVALID_PARAMETER);
    reset();
    struct d9b_packet truncated = p;
    base = (uintptr_t)&truncated + sizeof(truncated) - 1 - D3D9_WINDOW_SIZE;
    truncated.seal = D9B_DONE;
    assert(d9b_entry(&truncated) == STATUS_INVALID_PARAMETER && !truncated.seal && !calls);
    _Alignas(8) unsigned char storage[sizeof(p) + 1];
    memcpy(storage + 1, &p, sizeof(p));
    base = (uintptr_t)storage - 0x1234;
    assert(d9b_entry(storage + 1) == STATUS_INVALID_PARAMETER && !calls);
    reset();
    p.count = 0; reject();
    p.count = D9B_COMMANDS + 1; reject();
    reset();
    p.device = 0; reject();
    reset();
    p.commands[0].args.DrawIndexedPrimitive.primitive_type = D3DPT_POINTLIST; reject();
    reset();
    p.commands[0].args.DrawIndexedPrimitive.vertex_count = 0; reject();
    reset();
    p.commands[0].args.DrawIndexedPrimitive.primitive_count = 0; reject();

    reset();
    for (unsigned i = 1; i <= D9B_DRAWS; i++) p.commands[i] = p.commands[0];
    p.count = D9B_DRAWS + 1; reject();
    p.count = D9B_DRAWS;
    assert(!d9b_entry(&p) && p.seal == D9B_DONE && p.completed == D9B_DRAWS);
    reset();
    p.count = 3;
    p.commands[1].op = OP(SetVertexShaderConstantF);
    struct d3d9_Device9Ex_SetVertexShaderConstantF_params *v = &p.commands[1].args.SetVertexShaderConstantF;
    v->self = p.device;
    v->reg_idx = 224;
    v->count = D9B_PER_SET;
    p.commands[2].op = OP(SetPixelShaderConstantF);
    struct d3d9_Device9Ex_SetPixelShaderConstantF_params *s = &p.commands[2].args.SetPixelShaderConstantF;
    s->self = p.device;
    s->reg_idx = 223;
    s->count = 1;
    p.vectors = D9B_PER_SET + 1;
#define MALFORMED(field, value) do { uint32_t old = (field); (field) = (value); \
    reject(); (field) = old; } while (0)
    MALFORMED(p.commands[2].op, OP(Reset));
    MALFORMED(p.commands[2].reserved, 1);
    MALFORMED(p.vectors, D9B_VECTORS + 1);
    MALFORMED(p.vectors, D9B_PER_SET);
    MALFORMED(p.vectors, D9B_PER_SET + 2);
    MALFORMED(v->count, D9B_PER_SET + 1);
    MALFORMED(s->count, 0);
    MALFORMED(v->reg_idx, 225);
    MALFORMED(s->reg_idx, 224);
    MALFORMED(s->reg_idx, UINT32_MAX);
    MALFORMED(v->data, 1);
    MALFORMED(s->data, UINT32_MAX);
#undef MALFORMED
    s->self++; reject(); s->self--;
    mutate = 1;
    assert(!d9b_entry(&p) && p.completed == 3 && p.seal == D9B_DONE && calls == 3);
    assert(!p.failed_op && !p.hr && seen[0] == OP(DrawIndexedPrimitive));
    assert(seen[1] == OP(SetVertexShaderConstantF) && seen[2] == OP(SetPixelShaderConstantF));
    assert(D3D9_HOST_PTR(offsets[1]) == p.constants[0]);
    assert(D3D9_HOST_PTR(offsets[2]) == p.constants[D9B_PER_SET]);

    reset();
    p.count = D9B_COMMANDS;
    for (unsigned i = 0; i < p.count; i++) {
        p.commands[i].op = OP(SetRenderState);
        p.commands[i].args.SetRenderState.self = p.device;
    }
    assert(!d9b_entry(&p) && p.completed == D9B_COMMANDS && calls == p.count);
    for (unsigned i = 0; i < 2; i++) {
        calls = 0;
        fail_at = 2;
        fail_status = i ? STATUS_UNSUCCESSFUL : STATUS_SUCCESS;
        assert(d9b_entry(&p) == fail_status && p.seal == D9B_DONE);
        assert(p.completed == 1 && calls == 2 && p.failed_op == OP(SetRenderState) && p.hr == E_FAIL);
    }
    puts("PASS native D3D9 batch");
}

LONG deliver_packet(void *packet)
{
    struct d9b_packet *q = packet;
    base = (uintptr_t)q - 0x3000;
    calls = fail_at = mutate = 0;
    NTSTATUS status = d9b_entry(q);
    assert(!status && calls == q->count && q->completed == q->count && q->seal == D9B_DONE);
    for (unsigned j = 0; j < calls; j++) assert(seen[j] == q->commands[j].op);
    return status;
}
