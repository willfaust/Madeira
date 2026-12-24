/*
 * Xbox Game runtime Library
 *  GDK Component: XError and XGameInvite
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

#include "../private.h"
#include <atomic>

class XErrorImpl : public IXErrorImpl
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;
        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXErrorImpl ) )
        {
            AddRef();
            *out = static_cast<IXErrorImpl *>(this);
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }
    HRESULT WINAPI __PADDING__() override { return E_NOTIMPL; }

    void WINAPI XErrorSetCallback( XErrorCallback *callback, void *context ) override
    {
        TRACE( "callback %p, context %p\n", callback, context );
    }

    void WINAPI XErrorSetOptions( XErrorOptions optionsDebuggerPresent, XErrorOptions optionsDebuggerNotPresent ) override
    {
        TRACE( "opts %u / %u\n", static_cast<unsigned>(optionsDebuggerPresent), static_cast<unsigned>(optionsDebuggerNotPresent) );
    }

private:
    std::atomic<LONG> ref{ 1 };
};

class XGameInviteImpl : public IXGameInviteImpl2
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;
        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXGameInviteImpl ) ||
             iid == __uuidof( IXGameInviteImpl2 ) )
        {
            AddRef();
            *out = static_cast<IXGameInviteImpl2 *>(this);
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }

    HRESULT WINAPI XGameInviteRegisterForEvent( XTaskQueueHandle queue, void *context, XGameInviteEventCallback *callback, XTaskQueueRegistrationToken *token ) override
    {
        if (!token) return E_POINTER;
        token->token = ++nextToken;
        return S_OK;
    }

    BOOLEAN WINAPI XGameInviteUnregisterForEvent( XTaskQueueRegistrationToken token, BOOLEAN wait ) override
    {
        return TRUE;
    }

    HRESULT WINAPI XGameInviteRegisterForPendingEvent( XTaskQueueHandle queue, void *context, XGameInviteEventCallback *callback, XTaskQueueRegistrationToken *token ) override
    {
        if (!token) return E_POINTER;
        token->token = ++nextToken;
        return S_OK;
    }

    BOOLEAN WINAPI XGameInviteUnregisterForPendingEvent( XTaskQueueRegistrationToken token, BOOLEAN wait ) override
    {
        return TRUE;
    }

    HRESULT WINAPI XGameInviteAcceptPendingInvite( const char *inviteUri ) override
    {
        return S_OK;
    }

private:
    std::atomic<LONG> ref{ 1 };
    std::atomic<uint64_t> nextToken{ 1 };
};

static XErrorImpl x_error_impl_instance;
IXErrorImpl *x_error_impl = &x_error_impl_instance;

static XGameInviteImpl x_game_invite_impl_instance;
IXGameInviteImpl2 *x_game_invite_impl = &x_game_invite_impl_instance;

class XGameProtocolImpl : public IXGameProtocolImpl
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;
        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXGameProtocolImpl ) )
        {
            AddRef();
            *out = static_cast<IXGameProtocolImpl *>(this);
            return S_OK;
        }
        FIXME( "%s not implemented, returning E_NOINTERFACE.\n", debugstr_guid( &iid ) );
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }

    HRESULT WINAPI XGameProtocolRegisterForActivation( XTaskQueueHandle queue, void *context, XGameProtocolActivationCallback *callback, XTaskQueueRegistrationToken *token ) override
    {
        if (token) token->token = nextToken++;
        return S_OK;
    }

    BOOLEAN WINAPI XGameProtocolUnregisterForActivation( XTaskQueueRegistrationToken token, BOOLEAN wait ) override
    {
        return TRUE;
    }

private:
    std::atomic<LONG> ref{ 1 };
    std::atomic<uint64_t> nextToken{ 1 };
};

static XGameProtocolImpl x_game_protocol_impl_instance;
IXGameProtocolImpl *x_game_protocol_impl = &x_game_protocol_impl_instance;
