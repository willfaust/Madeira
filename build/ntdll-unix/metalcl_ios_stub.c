/* GPL-3.0-or-later WITH the Madeira Converter Exception, version 1.
 *
 * metalcl-ios stub (build 224): build/metalcl-ios (BOR1NG's MetalCL 1.4.0 sources) is not in this tree, so MetalCL is
 * never bound. virtual_ios.c still names metalcl_unix_call_funcs and madeira_metalcl_enabled; this file defines them
 * (disabled) so the library links. build.sh uses metalcl_ios_bind.c instead when build/metalcl-ios/src exists. */
const void *metalcl_unix_call_funcs[1] = { 0 };

int madeira_metalcl_enabled(void)
{
    return 0;
}
