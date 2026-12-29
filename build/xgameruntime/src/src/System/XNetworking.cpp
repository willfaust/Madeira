/*
 * Xbox Game runtime Library
 *  GDK Component: XNetworking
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
#include "QueuedEvents.h"
#include <atomic>
#include <cstring>

/* mcd2-xbox-online-1: what XNetworkingQuerySecurityInformationForUrl answers. No certificate to pin, so the web client's own TLS
 * check decides, and the two TLS versions a current Windows allows, as the WINHTTP_FLAG_SECURE_PROTOCOL_* bits the GDK
 * documents. A zero here would mean "no TLS version is allowed". Learnt from icex/ferestre's xgameruntime (LGPL-2.1+). */
static constexpr UINT32 kSecureProtocols = 0x00000800 /* TLS 1.2 */ | 0x00002000 /* TLS 1.3 */;

static HRESULT CALLBACK SecurityInformationProvider( XAsyncOp op, const XAsyncProviderData *data )
{
    if (op == XAsyncOp::DoWork)
    {
        ::XAsyncComplete( data->async, S_OK, sizeof( XNetworkingSecurityInformation ) );
    }
    else if (op == XAsyncOp::GetResult)
    {
        if (data->bufferSize < sizeof( XNetworkingSecurityInformation )) return E_NOT_SUFFICIENT_BUFFER;
        auto *out = static_cast<XNetworkingSecurityInformation *>(data->buffer);
        out->enabledHttpSecurityProtocolFlags = kSecureProtocols;
        out->thumbprintCount = 0;
        out->thumbprints = nullptr;
    }
    return S_OK;
}

class XNetworkingImpl : public IXNetworkingImpl2
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;

        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXNetworkingImpl ) ||
             iid == __uuidof( IXNetworkingImpl2 ) )
        {
            AddRef();
            *out = static_cast<IXNetworkingImpl2 *>(this);
            return S_OK;
        }

        FIXME( "%s not implemented, returning E_NOINTERFACE.\n", debugstr_guid( &iid ) );
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override
    {
        return static_cast<ULONG>(++ref);
    }

    ULONG WINAPI Release() noexcept override
    {
        return static_cast<ULONG>(--ref);
    }

    HRESULT WINAPI XNetworkingQueryPreferredLocalUdpMultiplayerPort( UINT16 *preferredLocalUdpMultiplayerPort ) override
    {
        if (!preferredLocalUdpMultiplayerPort) return E_POINTER;
        *preferredLocalUdpMultiplayerPort = 3074;
        return S_OK;
    }

    HRESULT WINAPI XNetworkingQueryPreferredLocalUdpMultiplayerPortAsync( XAsyncBlock *asyncBlock ) override
    {
        if (!asyncBlock) return E_INVALIDARG;
        HRESULT hr = ::XAsyncBegin( asyncBlock, nullptr, reinterpret_cast<const void *>(this), "XNetworkingPort",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                if (op == XAsyncOp::DoWork)
                {
                    ::XAsyncComplete( data->async, S_OK, sizeof( UINT16 ) );
                }
                else if (op == XAsyncOp::GetResult)
                {
                    if (data->bufferSize < sizeof( UINT16 )) return E_NOT_SUFFICIENT_BUFFER;
                    *static_cast<UINT16 *>(data->buffer) = 3074;
                }
                return S_OK;
            } );
        if (FAILED( hr )) return hr;
        return ::XAsyncSchedule( asyncBlock, 0 );
    }

    HRESULT WINAPI XNetworkingQueryPreferredLocalUdpMultiplayerPortAsyncResult( XAsyncBlock *asyncBlock, UINT16 *preferredLocalUdpMultiplayerPort ) override
    {
        if (!preferredLocalUdpMultiplayerPort) return E_POINTER;
        return ::XAsyncGetResult( asyncBlock, reinterpret_cast<const void *>(this), sizeof( UINT16 ), preferredLocalUdpMultiplayerPort, nullptr );
    }

    HRESULT WINAPI XNetworkingRegisterPreferredLocalUdpMultiplayerPortChanged( XTaskQueueHandle queue, void *context, XNetworkingPreferredLocalUdpMultiplayerPortChangedCallback *callback, XTaskQueueRegistrationToken *token ) override
    {
        if (!token) return E_POINTER;
        token->token = ++nextToken;
        return S_OK;
    }

    BOOLEAN WINAPI XNetworkingUnregisterPreferredLocalUdpMultiplayerPortChanged( XTaskQueueRegistrationToken token, BOOLEAN wait ) override
    {
        return TRUE;
    }

    HRESULT WINAPI XNetworkingQuerySecurityInformationForUrlAsync( const char *url, XAsyncBlock *asyncBlock ) override
    {
        if (!asyncBlock) return E_INVALIDARG;
        if (MadeiraXboxOnlineOn())
        {
            static std::atomic<int> lines{ 0 };
            if (++lines <= 12)
                MadeiraXboxLog( "[xbox-online] told the game which security %s needs rev=mcd2-xbox-online-1", MadeiraHostForLog( url ).c_str() );
            HRESULT begun = ::XAsyncBegin( asyncBlock, nullptr, reinterpret_cast<const void *>(this), "XNetworkingSecUrl", SecurityInformationProvider );
            if (FAILED( begun )) return begun;
            return ::XAsyncSchedule( asyncBlock, 0 );
        }
        HRESULT hr = ::XAsyncBegin( asyncBlock, nullptr, reinterpret_cast<const void *>(this), "XNetworkingSecUrl",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                if (op == XAsyncOp::DoWork) ::XAsyncComplete( data->async, E_NOTIMPL, 0 );
                return S_OK;
            } );
        if (FAILED( hr )) return hr;
        return ::XAsyncSchedule( asyncBlock, 0 );
    }

    HRESULT WINAPI XNetworkingQuerySecurityInformationForUrlAsyncResultSize( XAsyncBlock *asyncBlock, SIZE_T *securityInformationBufferByteCount ) override
    {
        if (MadeiraXboxOnlineOn()) return ::XAsyncGetResultSize( asyncBlock, securityInformationBufferByteCount );
        if (securityInformationBufferByteCount) *securityInformationBufferByteCount = 0;
        return E_NOTIMPL;
    }

    HRESULT WINAPI XNetworkingQuerySecurityInformationForUrlAsyncResult( XAsyncBlock *asyncBlock, SIZE_T securityInformationBufferByteCount, SIZE_T *securityInformationBufferByteCountUsed, UINT8 *securityInformationBuffer, XNetworkingSecurityInformation **securityInformation ) override
    {
        if (MadeiraXboxOnlineOn()) return SecurityInformationResult( asyncBlock, securityInformationBufferByteCount, securityInformationBufferByteCountUsed, securityInformationBuffer, securityInformation );
        if (securityInformationBufferByteCountUsed) *securityInformationBufferByteCountUsed = 0;
        if (securityInformation) *securityInformation = nullptr;
        return E_NOTIMPL;
    }

    HRESULT WINAPI XNetworkingQuerySecurityInformationForUrlUtf16Async( const WCHAR *url, XAsyncBlock *asyncBlock ) override
    {
        char host[256] = {};
        if (url && !WideCharToMultiByte( CP_UTF8, 0, url, -1, host, sizeof( host ), nullptr, nullptr )) host[0] = 0; /* for the log only */
        return XNetworkingQuerySecurityInformationForUrlAsync( host, asyncBlock );
    }

    HRESULT WINAPI XNetworkingQuerySecurityInformationForUrlUtf16AsyncResultSize( XAsyncBlock *asyncBlock, SIZE_T *securityInformationBufferByteCount ) override
    {
        if (MadeiraXboxOnlineOn()) return ::XAsyncGetResultSize( asyncBlock, securityInformationBufferByteCount );
        if (securityInformationBufferByteCount) *securityInformationBufferByteCount = 0;
        return E_NOTIMPL;
    }

    HRESULT WINAPI XNetworkingQuerySecurityInformationForUrlUtf16AsyncResult( XAsyncBlock *asyncBlock, SIZE_T securityInformationBufferByteCount, SIZE_T *securityInformationBufferByteCountUsed, UINT8 *securityInformationBuffer, XNetworkingSecurityInformation **securityInformation ) override
    {
        if (MadeiraXboxOnlineOn()) return SecurityInformationResult( asyncBlock, securityInformationBufferByteCount, securityInformationBufferByteCountUsed, securityInformationBuffer, securityInformation );
        if (securityInformationBufferByteCountUsed) *securityInformationBufferByteCountUsed = 0;
        if (securityInformation) *securityInformation = nullptr;
        return E_NOTIMPL;
    }

    HRESULT WINAPI XNetworkingVerifyServerCertificate( void *requestHandle, const XNetworkingSecurityInformation *securityInformation ) override
    {
        return S_OK;
    }

    HRESULT WINAPI XNetworkingGetConnectivityHint( XNetworkingConnectivityHint *connectivityHint ) override
    {
        if (!connectivityHint) return E_POINTER;
        std::memset( connectivityHint, 0, sizeof( *connectivityHint ) );
        connectivityHint->connectivityLevel = XNetworkingConnectivityLevelHint::InternetAccess;
        connectivityHint->connectivityCost = XNetworkingConnectivityCostHint::Unrestricted;
        connectivityHint->ianaInterfaceType = 6;
        connectivityHint->networkInitialized = TRUE;
        return S_OK;
    }

    HRESULT WINAPI XNetworkingRegisterConnectivityHintChanged( XTaskQueueHandle queue, void *context, XNetworkingConnectivityHintChangedCallback *callback, XTaskQueueRegistrationToken *token ) override
    {
        if (!token) return E_POINTER;
        token->token = ++nextToken;
        if (callback && MadeiraXboxEventsOn())   /* mcd2-xbox-events: the hint of now, once; it doesn't change later */
        {
            UINT64 queued = 0;
            const HRESULT hr = MadeiraQueueEvent( queue, [this, context, callback]
            {
                XNetworkingConnectivityHint hint;
                XNetworkingGetConnectivityHint( &hint );
                MadeiraXboxLog( "[xbox-events] told the game: network is there" );
                callback( context, &hint );
            }, &queued );
            MadeiraXboxLog( "[xbox-events] game listens for the network, hr=0x%08lx rev=mcd2-xbox-events-1", static_cast<unsigned long>(hr) );
            if (SUCCEEDED( hr )) token->token = queued;
        }
        return S_OK;
    }

    BOOLEAN WINAPI XNetworkingUnregisterConnectivityHintChanged( XTaskQueueRegistrationToken token, BOOLEAN wait ) override
    {
        MadeiraCancelEvent( token.token, wait );
        return TRUE;
    }

    HRESULT WINAPI XNetworkingQueryConfigurationSetting( XNetworkingConfigurationSetting configurationSetting, UINT64 *value ) override
    {
        if (!value) return E_POINTER;
        *value = 0;
        return S_OK;
    }

    HRESULT WINAPI XNetworkingSetConfigurationSetting( XNetworkingConfigurationSetting configurationParameter, UINT64 value ) override
    {
        return S_OK;
    }

    HRESULT WINAPI XNetworkingQueryStatistics( XNetworkingStatisticsType statisticsType, XNetworkingStatisticsBuffer *statisticsBuffer ) override
    {
        if (!statisticsBuffer) return E_POINTER;
        std::memset( statisticsBuffer, 0, sizeof( *statisticsBuffer ) );
        return S_OK;
    }

private:
    HRESULT SecurityInformationResult( XAsyncBlock *asyncBlock, SIZE_T size, SIZE_T *used, UINT8 *buffer, XNetworkingSecurityInformation **information )
    {
        const HRESULT hr = ::XAsyncGetResult( asyncBlock, reinterpret_cast<const void *>(this), size, buffer, used );
        if (information) *information = SUCCEEDED( hr ) ? reinterpret_cast<XNetworkingSecurityInformation *>(buffer) : nullptr;
        return hr;
    }

    std::atomic<LONG> ref{ 1 };
    std::atomic<uint64_t> nextToken{ 1 };
};

static XNetworkingImpl x_networking_impl_instance;
IXNetworkingImpl2 *x_networking_impl = &x_networking_impl_instance;
