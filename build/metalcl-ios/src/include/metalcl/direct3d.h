/* cl_khr_d3d10_sharing and cl_khr_d3d11_sharing, between libMetalCL.dylib and a host such as
 * Wine's opencl module. The library has no Direct3D: it has the memory objects, knows which of
 * them OpenCL holds, and has their commands. The host has the resources, and moves the contents:
 * docs/decisions/0009-direct3d.md. */
#ifndef METALCL_DIRECT3D_H
#define METALCL_DIRECT3D_H
#include <CL/cl.h>

/* Windows has these in cl_d3d10.h and cl_d3d11.h. The first two of each are also properties for
 * clCreateBufferWithProperties and clCreateImageWithProperties here, if mcl_client::direct3d is
 * set: the address of the resource, and the subresource. */
#ifndef _WIN32
#define CL_MEM_D3D10_RESOURCE_KHR 0x4015
#define CL_IMAGE_D3D10_SUBRESOURCE_KHR 0x4016
#define CL_MEM_D3D11_RESOURCE_KHR 0x401E
#define CL_IMAGE_D3D11_SUBRESOURCE_KHR 0x401F
#define CL_CONTEXT_D3D10_DEVICE_KHR 0x4014
#define CL_CONTEXT_D3D11_DEVICE_KHR 0x401D
#define CL_CONTEXT_D3D10_PREFER_SHARED_RESOURCES_KHR 0x402C
#define CL_CONTEXT_D3D11_PREFER_SHARED_RESOURCES_KHR 0x402D
#define CL_COMMAND_ACQUIRE_D3D10_OBJECTS_KHR 0x4017
#define CL_COMMAND_RELEASE_D3D10_OBJECTS_KHR 0x4018
#define CL_COMMAND_ACQUIRE_D3D11_OBJECTS_KHR 0x4020
#define CL_COMMAND_RELEASE_D3D11_OBJECTS_KHR 0x4021
#define CL_INVALID_D3D10_DEVICE_KHR -1002
#define CL_INVALID_D3D10_RESOURCE_KHR -1003
#define CL_D3D10_RESOURCE_ALREADY_ACQUIRED_KHR -1004
#define CL_D3D10_RESOURCE_NOT_ACQUIRED_KHR -1005
#define CL_INVALID_D3D11_DEVICE_KHR -1006
#define CL_INVALID_D3D11_RESOURCE_KHR -1007
#define CL_D3D11_RESOURCE_ALREADY_ACQUIRED_KHR -1008
#define CL_D3D11_RESOURCE_NOT_ACQUIRED_KHR -1009
#endif

#ifdef __cplusplus
extern "C"
#endif
/* Around the host's copies for an acquire or release command, which command_type tells. Before
 * them, with finish CL_FALSE: checks the arguments, and lets commands use acquired objects.
 * After them, with finish CL_TRUE: queues the command that the program sees, behind the events,
 * and keeps commands off released objects. */
cl_int CL_API_CALL clHandOverDirect3DObjectsMCL( cl_command_queue command_queue, cl_command_type command_type, cl_bool finish,
                                                 cl_uint num_objects, const cl_mem *mem_objects, cl_uint num_events_in_wait_list,
                                                 const cl_event *event_wait_list, cl_event *event );
#endif
