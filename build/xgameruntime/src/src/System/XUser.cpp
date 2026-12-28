/*
 * Xbox Game runtime Library
 *  GDK Component: XUser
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

#include <winsock2.h>
#include <ws2tcpip.h>
#include "../private.h"
#include "QueuedEvents.h"
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

static UINT64 GetConfiguredXuid()
{
    char buf[64] = {};
    if (GetEnvironmentVariableA( "MADEIRA_XBOX_XUID", buf, sizeof( buf ) ) > 0)
    {
        UINT64 val = std::strtoull( buf, nullptr, 10 );
        if (val != 0) return val;
    }
    return 2533274790395904ULL;
}

static std::string GetConfiguredGamertag()
{
    char buf[128] = {};
    if (GetEnvironmentVariableA( "MADEIRA_XBOX_GAMERTAG", buf, sizeof( buf ) ) > 0 && buf[0])
    {
        return std::string( buf );
    }
    return "MadeiraPlayer";
}

// camhawk (Madeira): a user exists only when the player is signed in to Xbox in Madeira.
bool MadeiraIsXboxSignedIn()
{
    char buf[8] = {};
    return GetEnvironmentVariableA( "MADEIRA_XBOX_SIGNED_IN", buf, sizeof( buf ) ) > 0 && buf[0] == '1';
}

static bool IsSignedIn()
{
    return MadeiraIsXboxSignedIn();
}

bool MadeiraQueryXodusIpc( const std::string &cmd, std::string &outReply )
{
    char keyBuf[128] = {};
    if (!GetEnvironmentVariableA( "MADEIRA_XBOX_IPC_KEY", keyBuf, sizeof( keyBuf ) ) || !keyBuf[0])
        return false;
    char portBuf[32] = {};
    if (!GetEnvironmentVariableA( "MADEIRA_XBOX_IPC_PORT", portBuf, sizeof( portBuf ) ) || !portBuf[0])
        return false;
    int port = std::atoi( portBuf );
    if (port <= 0 || port > 65535) return false;

    WSADATA wsa{};
    if (WSAStartup( MAKEWORD( 2, 2 ), &wsa ) != 0) return false;

    SOCKET sock = socket( AF_INET, SOCK_STREAM, IPPROTO_TCP );
    if (sock == INVALID_SOCKET) return false;

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons( static_cast<u_short>(port) );
    addr.sin_addr.s_addr = htonl( INADDR_LOOPBACK );

    bool ok = false;
    if (connect( sock, reinterpret_cast<sockaddr *>(&addr), sizeof( addr ) ) == 0)
    {
        std::string line = std::string( keyBuf ) + " " + cmd + "\n";
        if (send( sock, line.data(), static_cast<int>(line.size()), 0 ) == static_cast<int>(line.size()))
        {
            std::string resp;
            char tmp[1024];
            int n = 0;
            while ((n = recv( sock, tmp, sizeof( tmp ), 0 )) > 0)
            {
                resp.append( tmp, static_cast<size_t>(n) );
                if (std::memchr( tmp, '\n', static_cast<size_t>(n) )) break;
            }
            while (!resp.empty() && (resp.back() == '\n' || resp.back() == '\r')) resp.pop_back();
            // "OK" alone is an answer too: nothing to list, or done.
            if (resp == "OK" || resp.rfind( "OK ", 0 ) == 0)
            {
                outReply = resp.size() > 3 ? resp.substr( 3 ) : std::string();
                ok = true;
            }
        }
    }
    closesocket( sock );
    return ok;
}

struct XUser
{
    std::atomic<LONG> ref{ 1 };
    XUserLocalId localId{ 1 };
};

static XUser g_defaultUser;
static XUserHandle const kDefaultUserHandle = &g_defaultUser;

static HRESULT CompleteAsyncImmediate( XAsyncBlock *async, HRESULT hr )
{
    if (!async) return E_INVALIDARG;
    HRESULT beginHr = ::XAsyncBegin( async, reinterpret_cast<void *>(static_cast<INT_PTR>(hr)),
        reinterpret_cast<const void *>(CompleteAsyncImmediate), "CompleteAsyncImmediate",
        []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
        {
            if (op == XAsyncOp::DoWork)
            {
                HRESULT res = static_cast<HRESULT>(reinterpret_cast<INT_PTR>(data->context));
                ::XAsyncComplete( data->async, res, 0 );
            }
            return S_OK;
        } );
    if (FAILED( beginHr )) return beginHr;
    return ::XAsyncSchedule( async, 0 );
}

class XUserImpl : public IXUserImpl6, public IXUserGamertagImpl
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;

        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXUserImpl ) ||
             iid == __uuidof( IXUserImpl2 ) ||
             iid == __uuidof( IXUserImpl3 ) ||
             iid == __uuidof( IXUserImpl4 ) ||
             iid == __uuidof( IXUserImpl5 ) ||
             iid == __uuidof( IXUserImpl6 ) )
        {
            AddRef();
            *out = static_cast<IXUserImpl6 *>(this);
            return S_OK;
        }

        if ( iid == __uuidof( IXUserGamertagImpl ) )
        {
            AddRef();
            *out = static_cast<IXUserGamertagImpl *>(this);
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

    HRESULT WINAPI XUserDuplicateHandle( XUserHandle handle, XUserHandle *duplicatedHandle ) override
    {
        if (!duplicatedHandle) return E_POINTER;
        if (!handle) return E_INVALIDARG;
        ++handle->ref;
        *duplicatedHandle = handle;
        return S_OK;
    }

    void WINAPI XUserCloseHandle( XUserHandle user ) override
    {
        if (user && user != kDefaultUserHandle)
        {
            if (--user->ref == 0) delete user;
        }
        else if (user)
        {
            --user->ref;
        }
    }

    INT32 WINAPI XUserCompare( XUserHandle user1, XUserHandle user2 ) override
    {
        if (user1 == user2) return 0;
        if (!user1) return -1;
        if (!user2) return 1;
        return (user1->localId.value < user2->localId.value) ? -1 : (user1->localId.value > user2->localId.value ? 1 : 0);
    }

    HRESULT WINAPI XUserGetMaxUsers( UINT32 *maxUsers ) override
    {
        if (!maxUsers) return E_POINTER;
        *maxUsers = 1;
        return S_OK;
    }

    HRESULT WINAPI XUserAddAsync( XUserAddOptions options, XAsyncBlock *async ) override
    {
        TRACE( "options %u, async %p\n", static_cast<unsigned>(options), async );
        if (!async) return E_INVALIDARG;
        if (!IsSignedIn()) return CompleteAsyncImmediate( async, E_ABORT );
        HRESULT hr = ::XAsyncBegin( async, nullptr, reinterpret_cast<const void *>(kDefaultUserHandle), "XUserAddAsync",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                if (op == XAsyncOp::DoWork)
                {
                    ::XAsyncComplete( data->async, S_OK, sizeof( XUserHandle ) );
                }
                else if (op == XAsyncOp::GetResult)
                {
                    if (data->bufferSize < sizeof( XUserHandle )) return E_NOT_SUFFICIENT_BUFFER;
                    ++g_defaultUser.ref;
                    *static_cast<XUserHandle *>(data->buffer) = kDefaultUserHandle;
                }
                return S_OK;
            } );
        if (FAILED( hr )) return hr;
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XUserAddResult( XAsyncBlock *async, XUserHandle *newUser ) override
    {
        if (!newUser) return E_POINTER;
        return ::XAsyncGetResult( async, reinterpret_cast<const void *>(kDefaultUserHandle), sizeof( XUserHandle ), newUser, nullptr );
    }

    HRESULT WINAPI XUserGetLocalId( XUserHandle user, XUserLocalId *userLocalId ) override
    {
        if (!userLocalId) return E_POINTER;
        if (!user) return E_INVALIDARG;
        *userLocalId = user->localId;
        return S_OK;
    }

    HRESULT WINAPI XUserFindUserByLocalId( XUserLocalId userLocalId, XUserHandle *handle ) override
    {
        if (!handle) return E_POINTER;
        if (userLocalId.value == g_defaultUser.localId.value)
        {
            ++g_defaultUser.ref;
            *handle = kDefaultUserHandle;
            return S_OK;
        }
        *handle = nullptr;
        return HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
    }

    HRESULT WINAPI XUserGetId( XUserHandle user, UINT64 *userId ) override
    {
        if (!userId) return E_POINTER;
        if (!user) return E_INVALIDARG;
        *userId = GetConfiguredXuid();
        return S_OK;
    }

    HRESULT WINAPI XUserFindUserById( UINT64 userId, XUserHandle *handle ) override
    {
        if (!handle) return E_POINTER;
        if (userId == GetConfiguredXuid())
        {
            ++g_defaultUser.ref;
            *handle = kDefaultUserHandle;
            return S_OK;
        }
        *handle = nullptr;
        return HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
    }

    HRESULT WINAPI XUserGetIsGuest( XUserHandle user, BOOLEAN *isGuest ) override
    {
        if (!isGuest) return E_POINTER;
        if (!user) return E_INVALIDARG;
        *isGuest = FALSE;
        return S_OK;
    }

    HRESULT WINAPI XUserGetState( XUserHandle user, XUserState *state ) override
    {
        if (!state) return E_POINTER;
        if (!user) return E_INVALIDARG;
        *state = IsSignedIn() ? XUserState::SignedIn : XUserState::SignedOut;
        return S_OK;
    }

    HRESULT WINAPI __PADDING__() override
    {
        return E_NOTIMPL;
    }

    HRESULT WINAPI XUserGetGamerPictureAsync( XUserHandle user, XUserGamerPictureSize pictureSize, XAsyncBlock *async ) override
    {
        return CompleteAsyncImmediate( async, E_NOTIMPL );
    }

    HRESULT WINAPI XUserGetGamerPictureResultSize( XAsyncBlock *async, SIZE_T *bufferSize ) override
    {
        if (bufferSize) *bufferSize = 0;
        return E_NOTIMPL;
    }

    HRESULT WINAPI XUserGetGamerPictureResult( XAsyncBlock *async, SIZE_T bufferSize, void *buffer, SIZE_T *bufferUsed ) override
    {
        if (bufferUsed) *bufferUsed = 0;
        return E_NOTIMPL;
    }

    HRESULT WINAPI XUserGetAgeGroup( XUserHandle user, XUserAgeGroup *ageGroup ) override
    {
        if (!ageGroup) return E_POINTER;
        if (!user) return E_INVALIDARG;
        *ageGroup = XUserAgeGroup::Adult;
        return S_OK;
    }

    HRESULT WINAPI XUserCheckPrivilege( XUserHandle user, XUserPrivilegeOptions options, XUserPrivilege privilege, BOOLEAN *hasPrivilege, XUserPrivilegeDenyReason *reason ) override
    {
        if (!hasPrivilege) return E_POINTER;
        if (!user) return E_INVALIDARG;
        *hasPrivilege = TRUE;
        if (reason) *reason = XUserPrivilegeDenyReason::None;
        return S_OK;
    }

    HRESULT WINAPI XUserResolvePrivilegeWithUiAsync( XUserHandle user, XUserPrivilegeOptions options, XUserPrivilege privilege, XAsyncBlock *async ) override
    {
        return CompleteAsyncImmediate( async, S_OK );
    }

    HRESULT WINAPI XUserResolvePrivilegeWithUiResult( XAsyncBlock *async ) override
    {
        return ::XAsyncGetStatus( async, FALSE );
    }

    HRESULT WINAPI XUserGetTokenAndSignatureAsync( XUserHandle user, XUserGetTokenAndSignatureOptions options, const char *method, const char *url, SIZE_T headerCount, const XUserGetTokenAndSignatureHttpHeader *headers, SIZE_T bodySize, const void *bodyBuffer, XAsyncBlock *async ) override
    {
        if (!async) return E_INVALIDARG;
        std::string *reqUrl = new std::string( url ? url : "https://xboxlive.com" );
        HRESULT hr = ::XAsyncBegin( async, reqUrl, reinterpret_cast<const void *>(this), "XUserToken",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                auto *u = static_cast<std::string *>(data->context);
                if (op == XAsyncOp::DoWork)
                {
                    std::string tok;
                    if (!MadeiraQueryXodusIpc( (MadeiraXboxOnlineOn() ? "XSTSD " : "XSTS ") + *u, tok ))
                    {
                        ::XAsyncComplete( data->async, E_GAMEUSER_NO_PACKAGE_IDENTITY, 0 );
                        return S_OK;
                    }
                    *u = std::move( tok );
                    SIZE_T total = sizeof( XUserGetTokenAndSignatureData ) + u->size() + 2;
                    ::XAsyncComplete( data->async, S_OK, total );
                }
                else if (op == XAsyncOp::GetResult)
                {
                    SIZE_T total = sizeof( XUserGetTokenAndSignatureData ) + u->size() + 2;
                    if (data->bufferSize < total) return E_NOT_SUFFICIENT_BUFFER;
                    auto *out = static_cast<XUserGetTokenAndSignatureData *>(data->buffer);
                    char *tokDst = reinterpret_cast<char *>(out + 1);
                    std::memcpy( tokDst, u->c_str(), u->size() + 1 );
                    char *sigDst = tokDst + u->size() + 1;
                    *sigDst = '\0';
                    out->tokenSize = u->size() + 1;
                    out->signatureSize = 1;
                    out->token = tokDst;
                    out->signature = sigDst;
                }
                else if (op == XAsyncOp::Cleanup)
                {
                    delete u;
                }
                return S_OK;
            } );
        if (FAILED( hr ))
        {
            delete reqUrl;
            return hr;
        }
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XUserGetTokenAndSignatureResultSize( XAsyncBlock *async, SIZE_T *bufferSize ) override
    {
        return ::XAsyncGetResultSize( async, bufferSize );
    }

    HRESULT WINAPI XUserGetTokenAndSignatureResult( XAsyncBlock *async, SIZE_T bufferSize, void *buffer, XUserGetTokenAndSignatureData **ptrToBuffer, SIZE_T *bufferUsed ) override
    {
        if (ptrToBuffer) *ptrToBuffer = static_cast<XUserGetTokenAndSignatureData *>(buffer);
        return ::XAsyncGetResult( async, reinterpret_cast<const void *>(this), bufferSize, buffer, bufferUsed );
    }

    HRESULT WINAPI XUserGetTokenAndSignatureUtf16Async( XUserHandle user, XUserGetTokenAndSignatureOptions options, const WCHAR *method, const WCHAR *url, SIZE_T headerCount, const XUserGetTokenAndSignatureUtf16HttpHeader *headers, SIZE_T bodySize, const void *bodyBuffer, XAsyncBlock *async ) override
    {
        std::string utf8Url;
        if (url)
        {
            int len = WideCharToMultiByte( CP_UTF8, 0, url, -1, nullptr, 0, nullptr, nullptr );
            if (len > 1)
            {
                utf8Url.resize( static_cast<size_t>(len - 1) );
                WideCharToMultiByte( CP_UTF8, 0, url, -1, utf8Url.data(), len, nullptr, nullptr );
            }
        }
        if (!async) return E_INVALIDARG;
        std::string *reqUrl = new std::string( utf8Url.empty() ? "https://xboxlive.com" : utf8Url );
        HRESULT hr = ::XAsyncBegin( async, reqUrl, reinterpret_cast<const void *>(this), "XUserToken16",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                auto *u = static_cast<std::string *>(data->context);
                if (op == XAsyncOp::DoWork)
                {
                    std::string tok;
                    if (!MadeiraQueryXodusIpc( (MadeiraXboxOnlineOn() ? "XSTSD " : "XSTS ") + *u, tok ))
                    {
                        ::XAsyncComplete( data->async, E_GAMEUSER_NO_PACKAGE_IDENTITY, 0 );
                        return S_OK;
                    }
                    *u = std::move( tok );
                    int wlen = MultiByteToWideChar( CP_UTF8, 0, u->c_str(), -1, nullptr, 0 );
                    SIZE_T total = sizeof( XUserGetTokenAndSignatureUtf16Data ) + static_cast<SIZE_T>(wlen + 1) * sizeof( WCHAR );
                    ::XAsyncComplete( data->async, S_OK, total );
                }
                else if (op == XAsyncOp::GetResult)
                {
                    int wlen = MultiByteToWideChar( CP_UTF8, 0, u->c_str(), -1, nullptr, 0 );
                    SIZE_T total = sizeof( XUserGetTokenAndSignatureUtf16Data ) + static_cast<SIZE_T>(wlen + 1) * sizeof( WCHAR );
                    if (data->bufferSize < total) return E_NOT_SUFFICIENT_BUFFER;
                    auto *out = static_cast<XUserGetTokenAndSignatureUtf16Data *>(data->buffer);
                    WCHAR *tokDst = reinterpret_cast<WCHAR *>(out + 1);
                    MultiByteToWideChar( CP_UTF8, 0, u->c_str(), -1, tokDst, wlen );
                    WCHAR *sigDst = tokDst + wlen;
                    *sigDst = 0;
                    out->tokenCount = static_cast<SIZE_T>(wlen);
                    out->signatureCount = 1;
                    out->token = tokDst;
                    out->signature = sigDst;
                }
                else if (op == XAsyncOp::Cleanup)
                {
                    delete u;
                }
                return S_OK;
            } );
        if (FAILED( hr ))
        {
            delete reqUrl;
            return hr;
        }
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XUserGetTokenAndSignatureUtf16ResultSize( XAsyncBlock *async, SIZE_T *bufferSize ) override
    {
        return ::XAsyncGetResultSize( async, bufferSize );
    }

    HRESULT WINAPI XUserGetTokenAndSignatureUtf16Result( XAsyncBlock *async, SIZE_T bufferSize, void *buffer, XUserGetTokenAndSignatureUtf16Data **ptrToBuffer, SIZE_T *bufferUsed ) override
    {
        if (ptrToBuffer) *ptrToBuffer = static_cast<XUserGetTokenAndSignatureUtf16Data *>(buffer);
        return ::XAsyncGetResult( async, reinterpret_cast<const void *>(this), bufferSize, buffer, bufferUsed );
    }

    HRESULT WINAPI XUserResolveIssueWithUiAsync( XUserHandle user, const char *url, XAsyncBlock *async ) override
    {
        return CompleteAsyncImmediate( async, S_OK );
    }

    HRESULT WINAPI XUserResolveIssueWithUiResult( XAsyncBlock *async ) override
    {
        return ::XAsyncGetStatus( async, FALSE );
    }

    HRESULT WINAPI XUserResolveIssueWithUiUtf16Async( XUserHandle user, const WCHAR *url, XAsyncBlock *async ) override
    {
        return CompleteAsyncImmediate( async, S_OK );
    }

    HRESULT WINAPI XUserResolveIssueWithUiUtf16Result( XAsyncBlock *async ) override
    {
        return ::XAsyncGetStatus( async, FALSE );
    }

    HRESULT WINAPI XUserRegisterForChangeEvent( XTaskQueueHandle queue, void *context, XUserChangeEventCallback *callback, XTaskQueueRegistrationToken *token ) override
    {
        if (!token) return E_POINTER;
        token->token = ++nextToken;
        if (callback && IsSignedIn() && MadeiraXboxEventsOn())   /* mcd2-xbox-events */
        {
            UINT64 queued = 0;
            const HRESULT hr = MadeiraQueueEvent( queue, [context, callback]
            {
                MadeiraXboxLog( "[xbox-events] told the game: the player is signed in" );
                callback( context, g_defaultUser.localId, XUserChangeEvent::SignedInAgain );
            }, &queued );
            MadeiraXboxLog( "[xbox-events] game listens for the player, hr=0x%08lx rev=mcd2-xbox-events-1", static_cast<unsigned long>(hr) );
            if (SUCCEEDED( hr )) token->token = queued;
        }
        return S_OK;
    }

    BOOLEAN WINAPI XUserUnregisterForChangeEvent( XTaskQueueRegistrationToken token, BOOLEAN wait ) override
    {
        MadeiraCancelEvent( token.token, wait );
        return TRUE;
    }

    HRESULT WINAPI XUserGetSignOutDeferral( XUserSignOutDeferralHandle *deferral ) override
    {
        if (!deferral) return E_POINTER;
        *deferral = reinterpret_cast<XUserSignOutDeferralHandle>(0x2001);
        return S_OK;
    }

    void WINAPI XUserCloseSignOutDeferralHandle( XUserSignOutDeferralHandle deferral ) override
    {
    }

    HRESULT WINAPI XUserAddByIdWithUiAsync( UINT64 userId, XAsyncBlock *async ) override
    {
        return XUserAddAsync( XUserAddOptions::AddDefaultUserSilently, async );
    }

    HRESULT WINAPI XUserAddByIdWithUiResult( XAsyncBlock *async, XUserHandle *newUser ) override
    {
        return XUserAddResult( async, newUser );
    }

    HRESULT WINAPI XUserGetMsaTokenSilentlyAsync( XUserHandle user, XUserGetMsaTokenSilentlyOptions options, const char *scope, XAsyncBlock *async ) override
    {
        if (!async) return E_INVALIDARG;
        std::string *sc = new std::string( scope ? scope : "xboxlive.signin" );
        HRESULT hr = ::XAsyncBegin( async, sc, reinterpret_cast<const void *>(this), "XUserMsa",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                auto *s = static_cast<std::string *>(data->context);
                if (op == XAsyncOp::DoWork)
                {
                    std::string tok;
                    if (!MadeiraQueryXodusIpc( "MSA " + *s, tok ))
                    {
                        ::XAsyncComplete( data->async, E_GAMEUSER_NO_PACKAGE_IDENTITY, 0 );
                        return S_OK;
                    }
                    *s = std::move( tok );
                    ::XAsyncComplete( data->async, S_OK, s->size() + 1 );
                }
                else if (op == XAsyncOp::GetResult)
                {
                    if (data->bufferSize < s->size() + 1) return E_NOT_SUFFICIENT_BUFFER;
                    std::memcpy( data->buffer, s->c_str(), s->size() + 1 );
                }
                else if (op == XAsyncOp::Cleanup)
                {
                    delete s;
                }
                return S_OK;
            } );
        if (FAILED( hr ))
        {
            delete sc;
            return hr;
        }
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XUserGetMsaTokenSilentlyResult( XAsyncBlock *async, SIZE_T resultTokenSize, char *resultToken, SIZE_T *resultTokenUsed ) override
    {
        return ::XAsyncGetResult( async, reinterpret_cast<const void *>(this), resultTokenSize, resultToken, resultTokenUsed );
    }

    HRESULT WINAPI XUserGetMsaTokenSilentlyResultSize( XAsyncBlock *async, SIZE_T *tokenSize ) override
    {
        return ::XAsyncGetResultSize( async, tokenSize );
    }

    BOOLEAN WINAPI XUserIsStoreUser( XUserHandle user ) override
    {
        return user != nullptr;
    }

    HRESULT WINAPI XUserPlatformRemoteConnectSetEventHandlers( XTaskQueueHandle queue, XUserPlatformRemoteConnectEventHandlers *handlers ) override
    {
        return S_OK;
    }

    HRESULT WINAPI XUserPlatformRemoteConnectCancelPrompt( XUserPlatformOperation operation ) override
    {
        return S_OK;
    }

    HRESULT WINAPI XUserPlatformSpopPromptSetEventHandlers( XTaskQueueHandle queue, XUserPlatformSpopPromptEventHandler *handler, void *context ) override
    {
        return S_OK;
    }

    HRESULT WINAPI XUserPlatformSpopPromptComplete( XUserPlatformOperation operation, XUserPlatformOperationResult result ) override
    {
        return S_OK;
    }

    BOOLEAN WINAPI XUserIsSignOutPresent() override
    {
        return FALSE;
    }

    HRESULT WINAPI XUserSignOutAsync( XUserHandle user, XAsyncBlock *async ) override
    {
        return CompleteAsyncImmediate( async, S_OK );
    }

    HRESULT WINAPI XUserSignOutResult( XAsyncBlock *async ) override
    {
        return ::XAsyncGetStatus( async, FALSE );
    }

    HRESULT WINAPI XUserGetGamertag( XUserHandle user, XUserGamertagComponent gamertagComponent, SIZE_T gamertagSize, char *gamertag, SIZE_T *gamertagUsed ) override
    {
        if (!user) return E_INVALIDARG;
        std::string gt = GetConfiguredGamertag();
        const SIZE_T needed = gt.size() + 1;
        if (gamertagUsed) *gamertagUsed = needed;
        if (!gamertag || gamertagSize == 0) return E_NOT_SUFFICIENT_BUFFER;
        if (gamertagSize < needed)
        {
            std::memcpy( gamertag, gt.c_str(), gamertagSize - 1 );
            gamertag[gamertagSize - 1] = '\0';
            return E_NOT_SUFFICIENT_BUFFER;
        }
        std::memcpy( gamertag, gt.c_str(), needed );
        return S_OK;
    }

private:
    std::atomic<LONG> ref{ 1 };
    std::atomic<uint64_t> nextToken{ 1 };
};

static XUserImpl x_user_impl_instance;
IXUserImpl6 *x_user_impl = &x_user_impl_instance;

class XUserDeviceImpl : public IXUserDeviceImpl2
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;
        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXUserDeviceImpl ) ||
             iid == __uuidof( IXUserDeviceImpl2 ) )
        {
            AddRef();
            *out = static_cast<IXUserDeviceImpl2 *>(this);
            return S_OK;
        }
        FIXME( "%s not implemented, returning E_NOINTERFACE.\n", debugstr_guid( &iid ) );
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }

    HRESULT WINAPI XUserFindForDevice( const APP_LOCAL_DEVICE_ID *deviceId, XUserHandle *handle ) override
    {
        if (!handle) return E_POINTER;
        if (!IsSignedIn())
        {
            *handle = nullptr;
            return HRESULT_FROM_WIN32( ERROR_NOT_FOUND );
        }
        *handle = kDefaultUserHandle;
        return S_OK;
    }

    HRESULT WINAPI XUserRegisterForDeviceAssociationChanged( XTaskQueueHandle queue, void *context, XUserDeviceAssociationChangedCallback *callback, XTaskQueueRegistrationToken *token ) override
    {
        if (token) token->token = nextToken++;
        return S_OK;
    }

    BOOLEAN WINAPI XUserUnregisterForDeviceAssociationChanged( XTaskQueueRegistrationToken token, BOOLEAN wait ) override
    {
        return TRUE;
    }

    HRESULT WINAPI XUserGetDefaultAudioEndpointUtf16( XUserLocalId user, XUserDefaultAudioEndpointKind defaultAudioEndpointKind, SIZE_T endpointIdUtf16Count, WCHAR *endpointIdUtf16, SIZE_T *endpointIdUtf16Used ) override
    {
        if (endpointIdUtf16Used) *endpointIdUtf16Used = 1;
        if (endpointIdUtf16 && endpointIdUtf16Count > 0) endpointIdUtf16[0] = L'\0';
        return S_OK;
    }

    HRESULT WINAPI XUserRegisterForDefaultAudioEndpointUtf16Changed( XTaskQueueHandle queue, void *context, XUserDefaultAudioEndpointUtf16ChangedCallback *callback, XTaskQueueRegistrationToken *token ) override
    {
        if (token) token->token = nextToken++;
        return S_OK;
    }

    BOOLEAN WINAPI XUserUnregisterForDefaultAudioEndpointUtf16Changed( XTaskQueueRegistrationToken token, BOOLEAN wait ) override
    {
        return TRUE;
    }

    HRESULT WINAPI XUserFindControllerForUserWithUiAsync( XUserHandle user, XAsyncBlock *async ) override
    {
        if (!async) return E_INVALIDARG;
        HRESULT hr = ::XAsyncBegin( async, nullptr, reinterpret_cast<const void *>(this), "XUserFindCtrl",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                if (op == XAsyncOp::DoWork) ::XAsyncComplete( data->async, S_OK, sizeof( APP_LOCAL_DEVICE_ID ) );
                else if (op == XAsyncOp::GetResult)
                {
                    if (data->bufferSize < sizeof( APP_LOCAL_DEVICE_ID )) return E_NOT_SUFFICIENT_BUFFER;
                    std::memset( data->buffer, 0, sizeof( APP_LOCAL_DEVICE_ID ) );
                }
                return S_OK;
            } );
        if (FAILED( hr )) return hr;
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XUserFindControllerForUserWithUiResult( XAsyncBlock *async, APP_LOCAL_DEVICE_ID *deviceId ) override
    {
        if (!deviceId) return E_POINTER;
        return ::XAsyncGetResult( async, reinterpret_cast<const void *>(this), sizeof( APP_LOCAL_DEVICE_ID ), deviceId, nullptr );
    }

private:
    std::atomic<LONG> ref{ 1 };
    std::atomic<uint64_t> nextToken{ 1 };
};

static XUserDeviceImpl x_user_device_impl_instance;
IXUserDeviceImpl2 *x_user_device_impl = &x_user_device_impl_instance;
