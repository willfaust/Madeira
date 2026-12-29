/*
 * Xbox Game runtime Library
 *  The Store part: a licence token for the products the player owns
 *
 * Copyright 2026 Madeira contributors (camhawk)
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

/* mcd2-xbox-store-1: Minecraft Dungeons II asks the Store for a licence token right after its online sign-in and sends that token to
 * its own servers, which check what the player owns. Madeira said there is no Store, so the game had no token (error 0060).
 *
 * The token comes from Microsoft's licensing service, asked with the player's own Xbox sign-in (command LICENSE of Madeira's
 * bridge, build/xodus-ios). Microsoft decides what the player owns and signs the token; nothing is made up or kept here. When
 * there is no token the game gets an error, never an empty success. The rest of the Store answers as a Store that can't be
 * reached, and says in the log which part was asked for.
 *
 * Which calls this game needs was learnt from Blockintosh (BedrockOnMacOS patches/gdk/0013) and icex/ferestre; written fresh. */

#include "QueuedEvents.h"
#include <atomic>
#include <cctype>
#include <cstring>
#include <set>
#include <string>

bool MadeiraXboxStoreOn()
{
    static const bool on = MadeiraDungeons2Switch( "MADEIRA_XBOX_STORE" );
    return on;
}

namespace
{
constexpr SIZE_T kMaxProducts = 256;
constexpr SIZE_T kMaxCustom = 16 * 1024;
constexpr SIZE_T kMaxToken = 60000;

/* One line for each part of the Store a title asks for. */
void LogOnce( const char *name, const char *answer )
{
    static SRWLOCK lock = SRWLOCK_INIT;
    static std::set<std::string> seen;
    AcquireSRWLockExclusive( &lock );
    const bool first = seen.insert( name ).second;
    ReleaseSRWLockExclusive( &lock );
    if (first) MadeiraXboxLog( "[xbox-store] game asked %s: %s", name, answer );
}

HRESULT NotHere( const char *name )
{
    LogOnce( name, "not available" );
    return E_GAMESTORE_NETWORK_ERROR;
}

HRESULT Registered( XTaskQueueRegistrationToken *token, const char *name )
{
    static std::atomic<UINT64> next{ 0 };
    if (!token) return E_POINTER;
    LogOnce( name, "registered" );
    token->token = ++next;
    return S_OK;
}

/* A question whose answer is a list with nothing in it. */
const char kNothing = 0;

HRESULT CALLBACK NothingProvider( XAsyncOp op, const XAsyncProviderData *data )
{
    if (op == XAsyncOp::DoWork) ::XAsyncComplete( data->async, S_OK, sizeof( UINT32 ) );
    else if (op == XAsyncOp::GetResult)
    {
        if (data->bufferSize < sizeof( UINT32 )) return E_NOT_SUFFICIENT_BUFFER;
        *static_cast<UINT32 *>(data->buffer) = 0;
    }
    return S_OK;
}

HRESULT Nothing( XAsyncBlock *async, const char *name )
{
    if (!async) return E_INVALIDARG;
    LogOnce( name, "none" );
    const HRESULT hr = ::XAsyncBegin( async, nullptr, &kNothing, "XStoreNothing", NothingProvider );
    return FAILED( hr ) ? hr : ::XAsyncSchedule( async, 0 );
}

HRESULT NothingCount( XAsyncBlock *async, UINT32 *count )
{
    if (!async || !count) return E_INVALIDARG;
    return ::XAsyncGetResult( async, &kNothing, sizeof( *count ), count, nullptr );
}

const char kLicenceToken = 0;

bool IsStoreId( const char *id )
{
    if (!id || std::strlen( id ) != 12) return false;
    for (const char *c = id; *c; ++c) if (!std::isalnum( static_cast<unsigned char>(*c) )) return false;
    return true;
}

/* `text` holds the bridge's command until the token takes its place. */
HRESULT CALLBACK LicenceTokenProvider( XAsyncOp op, const XAsyncProviderData *data )
{
    auto *text = static_cast<std::string *>(data->context);
    switch (op)
    {
        case XAsyncOp::DoWork:
        {
            std::string token;
            const bool got = MadeiraQueryXodusIpc( *text, token ) && !token.empty() && token.size() <= kMaxToken;
            MadeiraXboxLog( "[xbox-store] licence token: %s", got ? "ok" : "none, the game gets an error" );
            if (got) *text = std::move( token );
            ::XAsyncComplete( data->async, got ? S_OK : E_GAMESTORE_NETWORK_ERROR, got ? text->size() + 1 : 0 );
            break;
        }
        case XAsyncOp::GetResult:
            if (data->bufferSize < text->size() + 1) return E_NOT_SUFFICIENT_BUFFER;
            std::memcpy( data->buffer, text->c_str(), text->size() + 1 );
            break;
        case XAsyncOp::Cleanup:
            delete text;
            break;
        default:
            break;
    }
    return S_OK;
}
}

class XStoreImplementation : public IXStoreImpl6
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;

        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXStoreImpl ) ||
             iid == __uuidof( IXStoreImpl2 ) ||
             iid == __uuidof( IXStoreImpl3 ) ||
             iid == __uuidof( IXStoreImpl4 ) ||
             iid == __uuidof( IXStoreImpl5 ) ||
             iid == __uuidof( IXStoreImpl6 ) )
        {
            AddRef();
            *out = static_cast<IXStoreImpl6 *>(this);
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

    HRESULT WINAPI XStoreCreateContext( const XUserHandle user, XStoreContextHandle *storeContextHandle ) override
    {
        if (!storeContextHandle) return E_POINTER;
        LogOnce( "XStoreCreateContext", "ok rev=mcd2-xbox-store-1" );
        *storeContextHandle = this;
        return S_OK;
    }

    void WINAPI XStoreCloseContextHandle( XStoreContextHandle storeContextHandle ) override {}

    HRESULT WINAPI XStoreQueryLicenseTokenAsync( const XStoreContextHandle storeContextHandle, const char **productIds, SIZE_T productIdsCount, const char *customDeveloperString, XAsyncBlock *async ) override
    {
        if (!async || !productIds || !productIdsCount || productIdsCount > kMaxProducts) return E_INVALIDARG;
        const std::string custom( customDeveloperString ? customDeveloperString : "" );
        if (custom.size() > kMaxCustom) return E_INVALIDARG;
        std::string products;
        for (SIZE_T i = 0; i < productIdsCount; ++i)
        {
            if (!IsStoreId( productIds[i] )) return E_INVALIDARG;
            products += (i ? "," : "") + std::string( productIds[i] );
        }
        char game[32] = {};
        const DWORD len = GetEnvironmentVariableA( "MADEIRA_XBOX_PRODUCT_ID", game, sizeof( game ) );
        MadeiraXboxLog( "[xbox-store] game asks for a licence token, products=%u game=%s", static_cast<unsigned>(productIdsCount),
                        len < sizeof( game ) && IsStoreId( game ) ? game : "unknown" );
        if (len >= sizeof( game ) || !IsStoreId( game )) return E_GAMESTORE_NETWORK_ERROR;

        /* "-" stands for no custom string */
        auto *text = new std::string( "LICENSE " + std::string( game ) + " " + products + " " +
            (custom.empty() ? "-" : Base64Encode( reinterpret_cast<const UINT8 *>(custom.data()), custom.size() )) );
        const HRESULT hr = ::XAsyncBegin( async, text, &kLicenceToken, "XStoreLicenseToken", LicenceTokenProvider );
        if (FAILED( hr ))
        {
            delete text;
            return hr;
        }
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XStoreQueryLicenseTokenResultSize( XAsyncBlock *async, SIZE_T *size ) override
    {
        return ::XAsyncGetResultSize( async, size );
    }

    HRESULT WINAPI XStoreQueryLicenseTokenResult( XAsyncBlock *async, SIZE_T size, char *result ) override
    {
        return ::XAsyncGetResult( async, &kLicenceToken, size, result, nullptr );
    }

    /* No licence handle is ever given out. */
    BOOLEAN WINAPI XStoreIsLicenseValid( const XStoreLicenseHandle storeLicenseHandle ) override { return FALSE; }

    HRESULT WINAPI XStoreQueryAssociatedProductsAsync( const XStoreContextHandle storeContextHandle, XStoreProductKind productKinds, UINT32 maxItemsToRetrievePerPage, XAsyncBlock *async ) override { return NotHere( "XStoreQueryAssociatedProductsAsync" ); }
    HRESULT WINAPI XStoreQueryAssociatedProductsResult( XAsyncBlock *async, XStoreProductQueryHandle *productQueryHandle ) override { if (productQueryHandle) *productQueryHandle = nullptr; return NotHere( "XStoreQueryAssociatedProductsResult" ); }
    HRESULT WINAPI XStoreQueryProductsAsync( const XStoreContextHandle storeContextHandle, XStoreProductKind productKinds, const char **storeIds, SIZE_T storeIdsCount, const char **actionFilters, SIZE_T actionFiltersCount, XAsyncBlock *async ) override { return NotHere( "XStoreQueryProductsAsync" ); }
    HRESULT WINAPI XStoreQueryProductsResult( XAsyncBlock *async, XStoreProductQueryHandle *productQueryHandle ) override { if (productQueryHandle) *productQueryHandle = nullptr; return NotHere( "XStoreQueryProductsResult" ); }
    HRESULT WINAPI XStoreQueryEntitledProductsAsync( const XStoreContextHandle storeContextHandle, XStoreProductKind productKinds, UINT32 maxItemsToRetrievePerPage, XAsyncBlock *async ) override { return NotHere( "XStoreQueryEntitledProductsAsync" ); }
    HRESULT WINAPI XStoreQueryEntitledProductsResult( XAsyncBlock *async, XStoreProductQueryHandle *productQueryHandle ) override { if (productQueryHandle) *productQueryHandle = nullptr; return NotHere( "XStoreQueryEntitledProductsResult" ); }
    HRESULT WINAPI XStoreQueryProductForCurrentGameAsync( const XStoreContextHandle storeContextHandle, XAsyncBlock *async ) override { return NotHere( "XStoreQueryProductForCurrentGameAsync" ); }
    HRESULT WINAPI XStoreQueryProductForCurrentGameResult( XAsyncBlock *async, XStoreProductQueryHandle *productQueryHandle ) override { if (productQueryHandle) *productQueryHandle = nullptr; return NotHere( "XStoreQueryProductForCurrentGameResult" ); }
    HRESULT WINAPI XStoreQueryProductForPackageAsync( const XStoreContextHandle storeContextHandle, XStoreProductKind productKinds, const char *packageIdentifier, XAsyncBlock *async ) override { return NotHere( "XStoreQueryProductForPackageAsync" ); }
    HRESULT WINAPI XStoreQueryProductForPackageResult( XAsyncBlock *async, XStoreProductQueryHandle *productQueryHandle ) override { if (productQueryHandle) *productQueryHandle = nullptr; return NotHere( "XStoreQueryProductForPackageResult" ); }
    HRESULT WINAPI XStoreEnumerateProductsQuery( const XStoreProductQueryHandle productQueryHandle, void *context, XStoreProductQueryCallback *callback ) override { return NotHere( "XStoreEnumerateProductsQuery" ); }
    BOOLEAN WINAPI XStoreProductsQueryHasMorePages( const XStoreProductQueryHandle productQueryHandle ) override { NotHere( "XStoreProductsQueryHasMorePages" ); return FALSE; }
    HRESULT WINAPI XStoreProductsQueryNextPageAsync( const XStoreProductQueryHandle productQueryHandle, XAsyncBlock *async ) override { return NotHere( "XStoreProductsQueryNextPageAsync" ); }
    HRESULT WINAPI XStoreProductsQueryNextPageResult( XAsyncBlock *async, XStoreProductQueryHandle *productQueryHandle ) override { if (productQueryHandle) *productQueryHandle = nullptr; return NotHere( "XStoreProductsQueryNextPageResult" ); }
    void WINAPI XStoreCloseProductsQueryHandle( XStoreProductQueryHandle productQueryHandle ) override {}
    HRESULT WINAPI XStoreAcquireLicenseForPackageAsync( const XStoreProductQueryHandle productQueryHandle, const char *packageIdentifier, XAsyncBlock *async ) override { return NotHere( "XStoreAcquireLicenseForPackageAsync" ); }
    HRESULT WINAPI XStoreAcquireLicenseForPackageResult( XAsyncBlock *async, XStoreLicenseHandle *storeLicenseHandle ) override { if (storeLicenseHandle) *storeLicenseHandle = nullptr; return NotHere( "XStoreAcquireLicenseForPackageResult" ); }
    void WINAPI XStoreCloseLicenseHandle( XStoreLicenseHandle storeLicenseHandle ) override {}
    HRESULT WINAPI XStoreCanAcquireLicenseForStoreIdAsync( const XStoreContextHandle storeContextHandle, const char *storeProductId, XAsyncBlock *async ) override { return NotHere( "XStoreCanAcquireLicenseForStoreIdAsync" ); }
    HRESULT WINAPI XStoreCanAcquireLicenseForStoreIdResult( XAsyncBlock *async, XStoreCanAcquireLicenseResult *storeCanAcquireLicense ) override { return NotHere( "XStoreCanAcquireLicenseForStoreIdResult" ); }
    HRESULT WINAPI XStoreCanAcquireLicenseForPackageAsync( const XStoreContextHandle storeContextHandle, const char *packageIdentifier, XAsyncBlock *async ) override { return NotHere( "XStoreCanAcquireLicenseForPackageAsync" ); }
    HRESULT WINAPI XStoreCanAcquireLicenseForPackageResult( XAsyncBlock *async, XStoreCanAcquireLicenseResult *storeCanAcquireLicense ) override { return NotHere( "XStoreCanAcquireLicenseForPackageResult" ); }
    HRESULT WINAPI XStoreQueryGameLicenseAsync( const XStoreContextHandle storeContextHandle, XAsyncBlock *async ) override { return NotHere( "XStoreQueryGameLicenseAsync" ); }
    HRESULT WINAPI XStoreQueryGameLicenseResult( XAsyncBlock *async, XStoreGameLicense *license ) override { return NotHere( "XStoreQueryGameLicenseResult" ); }
    HRESULT WINAPI XStoreQueryAddOnLicensesAsync( const XStoreContextHandle storeContextHandle, XAsyncBlock *async ) override { return Nothing( async, "XStoreQueryAddOnLicensesAsync" ); }
    HRESULT WINAPI XStoreQueryAddOnLicensesResultCount( XAsyncBlock *async, UINT32 *count ) override { return NothingCount( async, count ); }
    HRESULT WINAPI XStoreQueryAddOnLicensesResult( XAsyncBlock *async, UINT32 count, XStoreAddonLicense *addOnLicenses ) override { return !async ? E_INVALIDARG : count ? E_INVALIDARG : S_OK; }
    HRESULT WINAPI XStoreQueryConsumableBalanceRemainingAsync( const XStoreContextHandle storeContextHandle, const char *storeProductId, XAsyncBlock *async ) override { return NotHere( "XStoreQueryConsumableBalanceRemainingAsync" ); }
    HRESULT WINAPI XStoreQueryConsumableBalanceRemainingResult( XAsyncBlock *async, XStoreConsumableResult *consumableResult ) override { return NotHere( "XStoreQueryConsumableBalanceRemainingResult" ); }
    HRESULT WINAPI XStoreReportConsumableFulfillmentAsync( const XStoreContextHandle storeContextHandle, const char *storeProductId, UINT32 quantity, GUID trackingId, XAsyncBlock *async ) override { return NotHere( "XStoreReportConsumableFulfillmentAsync" ); }
    HRESULT WINAPI XStoreReportConsumableFulfillmentResult( XAsyncBlock *async, XStoreConsumableResult *consumableResult ) override { return NotHere( "XStoreReportConsumableFulfillmentResult" ); }
    HRESULT WINAPI XStoreGetUserCollectionsIdAsync( const XStoreContextHandle storeContextHandle, const char *serviceTicket, const char *publisherUserId, XAsyncBlock *async ) override { return NotHere( "XStoreGetUserCollectionsIdAsync" ); }
    HRESULT WINAPI XStoreGetUserCollectionsIdResultSize( XAsyncBlock *async, SIZE_T *size ) override { return NotHere( "XStoreGetUserCollectionsIdResultSize" ); }
    HRESULT WINAPI XStoreGetUserCollectionsIdResult( XAsyncBlock *async, SIZE_T size, char *result ) override { return NotHere( "XStoreGetUserCollectionsIdResult" ); }
    HRESULT WINAPI XStoreGetUserPurchaseIdAsync( const XStoreContextHandle storeContextHandle, const char *serviceTicket, const char *publisherUserId, XAsyncBlock *async ) override { return NotHere( "XStoreGetUserPurchaseIdAsync" ); }
    HRESULT WINAPI XStoreGetUserPurchaseIdResultSize( XAsyncBlock *async, SIZE_T *size ) override { return NotHere( "XStoreGetUserPurchaseIdResultSize" ); }
    HRESULT WINAPI XStoreGetUserPurchaseIdResult( XAsyncBlock *async, SIZE_T size, char *result ) override { return NotHere( "XStoreGetUserPurchaseIdResult" ); }
    HRESULT WINAPI __PADDING__() override { return NotHere( "__PADDING__" ); }
    HRESULT WINAPI __PADDING_2__() override { return NotHere( "__PADDING_2__" ); }
    HRESULT WINAPI __PADDING_3__() override { return NotHere( "__PADDING_3__" ); }
    HRESULT WINAPI XStoreShowPurchaseUIAsync( const XStoreContextHandle storeContextHandle, const char *storeId, const char *name, const char *extendedJsonData, XAsyncBlock *async ) override { return NotHere( "XStoreShowPurchaseUIAsync" ); }
    HRESULT WINAPI XStoreShowPurchaseUIResult( XAsyncBlock *async ) override { return NotHere( "XStoreShowPurchaseUIResult" ); }
    HRESULT WINAPI XStoreShowRateAndReviewUIAsync( const XStoreContextHandle storeContextHandle, XAsyncBlock *async ) override { return NotHere( "XStoreShowRateAndReviewUIAsync" ); }
    HRESULT WINAPI XStoreShowRateAndReviewUIResult( XAsyncBlock *async, XStoreRateAndReviewResult *result ) override { return NotHere( "XStoreShowRateAndReviewUIResult" ); }
    HRESULT WINAPI XStoreShowRedeemTokenUIAsync( const XStoreContextHandle storeContextHandle, const char *token, const char **allowedStoreIds, SIZE_T allowedStoreIdsCount, BOOLEAN disallowCsvRedemption, XAsyncBlock *async ) override { return NotHere( "XStoreShowRedeemTokenUIAsync" ); }
    HRESULT WINAPI XStoreShowRedeemTokenUIResult( XAsyncBlock *async ) override { return NotHere( "XStoreShowRedeemTokenUIResult" ); }
    HRESULT WINAPI XStoreQueryGameAndDlcPackageUpdatesAsync( const XStoreContextHandle storeContextHandle, XAsyncBlock *async ) override { return Nothing( async, "XStoreQueryGameAndDlcPackageUpdatesAsync" ); }
    HRESULT WINAPI XStoreQueryGameAndDlcPackageUpdatesResultCount( XAsyncBlock *async, UINT32 *count ) override { return NothingCount( async, count ); }
    HRESULT WINAPI XStoreQueryGameAndDlcPackageUpdatesResult( XAsyncBlock *async, UINT32 count, XStorePackageUpdate *packageUpdates ) override { return !async ? E_INVALIDARG : count ? E_INVALIDARG : S_OK; }
    HRESULT WINAPI XStoreDownloadPackageUpdatesAsync( const XStoreContextHandle storeContextHandle, const char **packageIdentifiers, SIZE_T packageIdentifiersCount, XAsyncBlock *async ) override { return NotHere( "XStoreDownloadPackageUpdatesAsync" ); }
    HRESULT WINAPI XStoreDownloadPackageUpdatesResult( XAsyncBlock *async ) override { return NotHere( "XStoreDownloadPackageUpdatesResult" ); }
    HRESULT WINAPI XStoreDownloadAndInstallPackageUpdatesAsync( const XStoreContextHandle storeContextHandle, const char **packageIdentifiers, SIZE_T packageIdentifiersCount, XAsyncBlock *async ) override { return NotHere( "XStoreDownloadAndInstallPackageUpdatesAsync" ); }
    HRESULT WINAPI XStoreDownloadAndInstallPackageUpdatesResult( XAsyncBlock *async ) override { return NotHere( "XStoreDownloadAndInstallPackageUpdatesResult" ); }
    HRESULT WINAPI XStoreDownloadAndInstallPackagesAsync( const XStoreContextHandle storeContextHandle, const char **storeIds, SIZE_T storeIdsCount, XAsyncBlock *async ) override { return NotHere( "XStoreDownloadAndInstallPackagesAsync" ); }
    HRESULT WINAPI XStoreDownloadAndInstallPackagesResultCount( XAsyncBlock *async, UINT32 *count ) override { return NotHere( "XStoreDownloadAndInstallPackagesResultCount" ); }
    HRESULT WINAPI XStoreDownloadAndInstallPackagesResult( XAsyncBlock *async, UINT32 count, char **packageIdentifiers ) override { return NotHere( "XStoreDownloadAndInstallPackagesResult" ); }
    HRESULT WINAPI XStoreQueryPackageIdentifier( const char *storeId, SIZE_T size, char *packageIdentifier ) override { return NotHere( "XStoreQueryPackageIdentifier" ); }
    HRESULT WINAPI XStoreRegisterGameLicenseChanged( XStoreContextHandle storeContextHandle, XTaskQueueHandle queue, void *context, XStoreGameLicenseChangedCallback *callback, XTaskQueueRegistrationToken *token ) override { return Registered( token, "XStoreRegisterGameLicenseChanged" ); }
    BOOLEAN WINAPI XStoreUnregisterGameLicenseChanged( XStoreContextHandle storeContextHandle, XTaskQueueRegistrationToken token, BOOLEAN wait ) override { return TRUE; }
    HRESULT WINAPI XStoreRegisterPackageLicenseLost( XStoreLicenseHandle licenseHandle, XTaskQueueHandle queue, void *context, XStorePackageLicenseLostCallback *callback, XTaskQueueRegistrationToken *token ) override { return Registered( token, "XStoreRegisterPackageLicenseLost" ); }
    BOOLEAN WINAPI XStoreUnregisterPackageLicenseLost( XStoreLicenseHandle licenseHandle, XTaskQueueRegistrationToken token, BOOLEAN wait ) override { return TRUE; }
    BOOLEAN WINAPI XStoreIsAvailabilityPurchasable( const XStoreAvailability availability ) override { NotHere( "XStoreIsAvailabilityPurchasable" ); return FALSE; }
    HRESULT WINAPI XStoreAcquireLicenseForDurablesAsync( const XStoreContextHandle storeContextHandle, const char *storeId, XAsyncBlock *async ) override { return NotHere( "XStoreAcquireLicenseForDurablesAsync" ); }
    HRESULT WINAPI XStoreAcquireLicenseForDurablesResult( XAsyncBlock *async, XStoreLicenseHandle *storeLicenseHandle ) override { if (storeLicenseHandle) *storeLicenseHandle = nullptr; return NotHere( "XStoreAcquireLicenseForDurablesResult" ); }
    HRESULT WINAPI XStoreShowAssociatedProductsUIAsync( const XStoreContextHandle storeContextHandle, const char *storeId, XStoreProductKind productKinds, XAsyncBlock *async ) override { return NotHere( "XStoreShowAssociatedProductsUIAsync" ); }
    HRESULT WINAPI XStoreShowAssociatedProductsUIResult( XAsyncBlock *async ) override { return NotHere( "XStoreShowAssociatedProductsUIResult" ); }
    HRESULT WINAPI XStoreShowProductPageUIAsync( const XStoreContextHandle storeContextHandle, const char *storeId, XAsyncBlock *async ) override { return NotHere( "XStoreShowProductPageUIAsync" ); }
    HRESULT WINAPI XStoreShowProductPageUIResult( XAsyncBlock *async ) override { return NotHere( "XStoreShowProductPageUIResult" ); }
    HRESULT WINAPI XStoreQueryAssociatedProductsForStoreIdAsync( const XStoreContextHandle storeContextHandle, const char *storeId, XStoreProductKind productKinds, UINT32 maxItemsToRetrievePerPage, XAsyncBlock *async ) override { return NotHere( "XStoreQueryAssociatedProductsForStoreIdAsync" ); }
    HRESULT WINAPI XStoreQueryAssociatedProductsForStoreIdResult( XAsyncBlock *async, XStoreProductQueryHandle *productQueryHandle ) override { if (productQueryHandle) *productQueryHandle = nullptr; return NotHere( "XStoreQueryAssociatedProductsForStoreIdResult" ); }
    HRESULT WINAPI XStoreQueryPackageUpdatesAsync( XStoreContextHandle storeContextHandle, const char **packageIdentifiers, SIZE_T packageIdentifiersCount, XAsyncBlock *async ) override { return Nothing( async, "XStoreQueryPackageUpdatesAsync" ); }
    HRESULT WINAPI XStoreQueryPackageUpdatesResultCount( XAsyncBlock *async, UINT32 *count ) override { return NothingCount( async, count ); }
    HRESULT WINAPI XStoreQueryPackageUpdatesResult( XAsyncBlock *async, UINT32 count, XStorePackageUpdate *packageUpdates ) override { return !async ? E_INVALIDARG : count ? E_INVALIDARG : S_OK; }
    HRESULT WINAPI XStoreShowGiftingUIAsync( XStoreContextHandle storeContextHandle, const char *storeId, const char *name, const char *extendedJsonData, XAsyncBlock *async ) override { return NotHere( "XStoreShowGiftingUIAsync" ); }
    HRESULT WINAPI XStoreShowGiftingUIResult( XAsyncBlock *async ) override { return NotHere( "XStoreShowGiftingUIResult" ); }

private:
    std::atomic<LONG> ref{ 1 };
};

static XStoreImplementation x_store_impl_instance;
IXStoreImpl6 *x_store_impl = &x_store_impl_instance;
