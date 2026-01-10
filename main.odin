package main

// TODO: #simd
// TODO: `MTLTextureType.typeCube` https://developer.apple.com/documentation/metal/mtltexturetype/typecube
// TODO: chunks not loading in if there is a lot of stuff going the pool - let's just have one thread for terrain, one thread for meshes and that's it. (it will also be much easier to control the ORDER in which tasks are taken out of the queue. Also, it's not ACTUALLY THAT HARD to use a queue with a mutex slapepd on it.)

import "base:runtime"
import c "core:c"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:math/noise"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import NS "core:sys/darwin/Foundation"
import "core:thread"
import MTL "vendor:darwin/metal"
import CA "vendor:darwin/quartzcore"
import "vendor:glfw"
import stbi "vendor:stb/image"

Generation :: u64

CHUNK_WIDTH :: 16
CHUNK_HEIGHT :: 64

ATLAS_BLOCK_WIDTH :: 16
ATLAS_LEVELS :: 4

// __Entity__ :: struct {
// 	generation: Generation,
// 	pos:        [3]f32,
// }

// Entity_Handle :: struct {
// 	generation: Generation,
// 	__ptr__:    ^__Entity__,
// }

Texture :: struct {
	tex:                     ^MTL.Texture,
	width, height, channels: c.int, // TODO: aren't they part of MTL.Texture
	device:                  ^MTL.Device, // TODO: we only have one device, what's the point
}

Vertex_Data :: struct #align (16) {
	position:                       [4]f32,
	texture_coordinate_and_overlay: [4]f32,
}

Transformation_Data :: struct #align (16) {
	model_matrix, view_matrix, perspective_matrix: matrix[4, 4]f32,
}

Engine :: struct {
	device:                     ^MTL.Device,
	glfw_window:                glfw.WindowHandle,
	metal_window:               ^NS.Window,
	metal_layer:                ^CA.MetalLayer,
	// entities:              [4096]__Entity__,
	metal_drawable:             ^CA.MetalDrawable,
	program_library:            ^MTL.Library,
	command_queue:              ^MTL.CommandQueue,
	command_buffer:             ^MTL.CommandBuffer,
	metal_render_PSO:           ^MTL.RenderPipelineState,
	transparent_render_PSO:     ^MTL.RenderPipelineState,
	square_vertex_buffer:       ^MTL.Buffer,
	// grass_texture:              Texture,
	atlas_texture:              Texture,
	atlas_info_buffer:          ^MTL.Buffer,
	time_buffer:                ^MTL.Buffer,
	camera_pos_buffer:          ^MTL.Buffer,
	fog_params_buffer:          ^MTL.Buffer,
	is_underwater_buffer:       ^MTL.Buffer,
	cube_vertex_buffer:         ^MTL.Buffer,
	cube_index_buffer:          ^MTL.Buffer,
	// transformation_buffer:      ^MTL.Buffer,
	depth_stencil_state:        ^MTL.DepthStencilState,
	transparent_depth_state:    ^MTL.DepthStencilState,
	msaa_render_target_texture: ^MTL.Texture,
	depth_texture:              ^MTL.Texture,
	callback_context:           runtime.Context,
	render_pass_descriptor:     ^MTL.RenderPassDescriptor,
	chunks:                     map[Chunk_Pos]^Chunk,
	camera_pos:                 [3]f32,
	camera_yaw:                 f32,
	camera_pitch:               f32,
	last_mouse_x:               f64,
	last_mouse_y:               f64,
	first_mouse:                bool,
	vertices_mode:              bool,
	last_v_key_state:           i32,
}

engine: Engine

camera_speed: f32 : 1.5
mouse_sensitivity: f32 : 0.002

// destroy_entity :: proc(entity: Entity_Handle) {
// 	if entity.generation != entity.__ptr__.generation {
// 		return
// 	}
// 	entity.__ptr__.generation += 1
// }

// get_entity :: proc(entity: Entity_Handle) -> ^__Entity__ {
// 	if entity.generation != entity.__ptr__.generation {
// 		return nil
// 	}
// 	return entity.__ptr__
// }

// create_entity :: proc() -> Entity_Handle {
// 	for i in 0 ..< len(engine.entities) {
// 		ptr := &engine.entities[i]
// 		return Entity_Handle{generation = ptr.generation, __ptr__ = ptr}
// 	}
// 	panic("No available entity slots")
// }

texture_make :: proc(
	filepath: cstring,
	device: ^MTL.Device,
) -> (
	texture: Texture,
	err: ^NS.Error,
) {
	texture.device = device

	stbi.set_flip_vertically_on_load(1)

	image := stbi.load(filepath, &texture.width, &texture.height, &texture.channels, 4)
	assert(image != nil)
	defer stbi.image_free(image)

	desc := NS.new(MTL.TextureDescriptor)
	// defer desc->release() // TODO: ???
	desc->setPixelFormat(.RGBA8Unorm)
	desc->setWidth(NS.UInteger(texture.width))
	desc->setHeight(NS.UInteger(texture.height))

	texture.tex = device->newTexture(desc)

	region := MTL.Region{{0, 0, 0}, {NS.Integer(texture.width), NS.Integer(texture.height), 1}}
	bytesPerRow := 4 * texture.width

	texture.tex->replaceRegion(region, 0, image, NS.UInteger(bytesPerRow))

	return
}

texture_free :: proc(texture: Texture) {
	texture.tex->release()
}

Image_Id :: enum {
	Missing,
	Dirt,
	Grass_Top,
	Grass_Side,
	Stone,
	Water,
	Water_Source_Animated,
	Sand,
	Snow_Top,
	Snow_Side,
}

@(rodata)
image_id_filepath: [Image_Id]cstring = {
	.Missing               = "assets/rpg16/misc/unknown_object.png",
	.Dirt                  = "assets/rpg16/default/default_dirt.png",
	.Grass_Top             = "assets/rpg16/default/default_grass.png",
	.Grass_Side            = "assets/rpg16/default/default_grass_side.png",
	.Stone                 = "assets/rpg16/default/default_stone.png",
	.Water                 = "assets/rpg16/default/default_water.png",
	.Water_Source_Animated = "assets/rpg16/default/default_water_source_animated.png",
	.Sand                  = "assets/rpg16/default/default_sand.png",
	.Snow_Top              = "assets/rpg16/default/default_snow.png",
	.Snow_Side             = "assets/rpg16/default/default_snow_side.png",
}

@(rodata)
image_id_animated: [Image_Id]bool = {
	.Missing               = false,
	.Dirt                  = false,
	.Grass_Top             = false,
	.Grass_Side            = false,
	.Stone                 = false,
	.Water                 = true,
	.Water_Source_Animated = true,
	.Sand                  = false,
	.Snow_Top              = false,
	.Snow_Side             = false,
}

MAX_IMAGES_PER_FACE :: 2

// @(rodata)
cube_kind_sides_image_ids: [Cube_Kind][Direction][MAX_IMAGES_PER_FACE]Image_Id = {
	.Air = {.East = nil, .West = nil, .North = nil, .South = nil, .Up = nil, .Down = nil},
	.Stone = {
		.East = {.Stone, nil},
		.West = {.Stone, nil},
		.North = {.Stone, nil},
		.South = {.Stone, nil},
		.Up = {.Stone, nil},
		.Down = {.Stone, nil},
	},
	.Dirt = {
		.East = {.Dirt, nil},
		.West = {.Dirt, nil},
		.North = {.Dirt, nil},
		.South = {.Dirt, nil},
		.Up = {.Dirt, nil},
		.Down = {.Dirt, nil},
	},
	.Grass = {
		.East = {.Dirt, .Grass_Side},
		.West = {.Dirt, .Grass_Side},
		.North = {.Dirt, .Grass_Side},
		.South = {.Dirt, .Grass_Side},
		.Up = {.Grass_Top, nil},
		.Down = {.Dirt, nil},
	},
	.Water = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {.Water_Source_Animated, nil},
		.Down = {.Water_Source_Animated, nil},
	},
	.Sand = {
		.East = {.Sand, nil},
		.West = {.Sand, nil},
		.North = {.Sand, nil},
		.South = {.Sand, nil},
		.Up = {.Sand, nil},
		.Down = {.Sand, nil},
	},
	.Snow = {
		.East = {.Dirt, .Snow_Side},
		.West = {.Dirt, .Snow_Side},
		.North = {.Dirt, .Snow_Side},
		.South = {.Dirt, .Snow_Side},
		.Up = {.Snow_Top, nil},
		.Down = {.Dirt, nil},
	},
	.Log = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {nil, nil},
		.Down = {nil, nil},
	},
	.Leaves = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {nil, nil},
		.Down = {nil, nil},
	},
	.Cloud = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {nil, nil},
		.Down = {nil, nil},
	},
	.Bush = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {nil, nil},
		.Down = {nil, nil},
	},
	.Bluebell = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {nil, nil},
		.Down = {nil, nil},
	},
	.Dandelion = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {nil, nil},
		.Down = {nil, nil},
	},
	.Rose = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {nil, nil},
		.Down = {nil, nil},
	},
	.Lavender = {
		.East = {nil, nil},
		.West = {nil, nil},
		.North = {nil, nil},
		.South = {nil, nil},
		.Up = {nil, nil},
		.Down = {nil, nil},
	},
}

Image_Pos :: struct {
	using pos: [2]int,
	size:      [2]int,
}

Atlas_Info :: struct #align (16) {
	atlas_width:     f32,
	atlas_height:    f32,
	image_positions: [len(Image_Id)][2]f32,
	image_sizes:     [len(Image_Id)][2]f32,
	image_animated:  [len(Image_Id)]u32,
}

image_id_to_pos: [Image_Id]Image_Pos

make_atlas :: proc(
	command_queue: ^MTL.CommandQueue,
	device: ^MTL.Device,
) -> (
	texture: Texture,
	atlas_info_buffer: ^MTL.Buffer,
	err: ^NS.Error,
) {
	texture.device = engine.device

	stbi.set_flip_vertically_on_load(1)

	Image_Info :: struct {
		width, height, channels: c.int,
		data:                    [^]u8,
		x_offset:                c.int,
		image_id:                Image_Id,
	}

	image_infos := make([dynamic]Image_Info)
	defer delete(image_infos)
	defer for info in image_infos do stbi.image_free(info.data)

	total_width: c.int = 0
	max_height: c.int = 0

	for image_id in Image_Id {
		filepath := image_id_filepath[image_id]
		width: c.int
		height: c.int
		channels: c.int
		image_data := stbi.load(filepath, &width, &height, &channels, 0)
		if image_data == nil {
			log.errorf("Failed to load image: %v, reason: %v", filepath, stbi.failure_reason())
			// TODO: load .Missing instead (make image_infos into a [Image_Id]Image_Info first)
			continue
		}
		if channels != 3 && channels != 4 {
			log.errorf("Image %v has %v channels, expected 3 or 4", filepath, channels)
			// TODO: load .Missing instead (make image_infos into a [Image_Id]Image_Info first)
			continue
		}

		info := Image_Info {
			width    = width,
			height   = height,
			channels = channels,
			data     = image_data,
			image_id = image_id,
			x_offset = total_width,
		}
		append(&image_infos, info)

		total_width += width
		if height > max_height do max_height = height
	}

	desc := NS.new(MTL.TextureDescriptor)
	defer desc->release()
	desc->setTextureType(.Type2D)
	desc->setPixelFormat(.RGBA8Unorm)
	desc->setWidth(NS.UInteger(total_width))
	desc->setHeight(NS.UInteger(max_height))
	desc->setMipmapLevelCount(NS.UInteger(ATLAS_LEVELS))
	desc->setUsage({.ShaderRead})

	texture.tex = engine.device->newTexture(desc)
	log.assertf(texture.tex != nil, "Failed to create atlas texture")

	ATLAS_CHANNELS :: 4
	atlas_bytes_per_row := c.int(ATLAS_CHANNELS) * total_width
	atlas_data := make([]u8, atlas_bytes_per_row * max_height)
	defer delete(atlas_data)

	for info in image_infos {
		image_bytes_per_row := c.int(info.channels) * info.width

		for y in 0 ..< info.height do for x in 0 ..< info.width {
			source_idx := y * image_bytes_per_row + x * c.int(info.channels)
			target_idx := y * atlas_bytes_per_row + (info.x_offset + x) * ATLAS_CHANNELS

			atlas_data[target_idx + 0] = info.data[source_idx + 0]
			atlas_data[target_idx + 1] = info.data[source_idx + 1]
			atlas_data[target_idx + 2] = info.data[source_idx + 2]
			atlas_data[target_idx + 3] = info.data[source_idx + 3] if info.channels == 4 else 255
		}

		image_id_to_pos[info.image_id] = {
			pos  = {int(info.x_offset), 0},
			size = {int(info.width), int(info.height)},
		}
	}

	texture.tex->replaceRegion(
		{{0, 0, 0}, {NS.Integer(total_width), NS.Integer(max_height), 1}},
		0,
		raw_data(atlas_data),
		NS.UInteger(atlas_bytes_per_row),
	)

	command_buffer := command_queue->commandBuffer()
	blit_encoder := command_buffer->blitCommandEncoder()
	blit_encoder->generateMipmapsForTexture(texture.tex)
	blit_encoder->endEncoding()
	command_buffer->commit()
	command_buffer->waitUntilCompleted()

	texture.width = total_width
	texture.height = max_height
	texture.channels = ATLAS_CHANNELS

	atlas_info := Atlas_Info {
		atlas_width  = f32(total_width),
		atlas_height = f32(max_height),
	}

	for image_id in Image_Id {
		pos := image_id_to_pos[image_id]
		atlas_info.image_positions[image_id] = {f32(pos.pos[0]), f32(pos.pos[1])}
		atlas_info.image_sizes[image_id] = {f32(pos.size[0]), f32(pos.size[1])}
		if image_id_animated[image_id] {
			atlas_info.image_animated[image_id] = 1
		} else {
			atlas_info.image_animated[image_id] = 0
		}
	}

	atlas_info_bytes := mem.slice_ptr(cast(^u8)&atlas_info, size_of(Atlas_Info))
	atlas_info_buffer = device->newBufferWithBytes(atlas_info_bytes, {})

	return
}

framebuffer_size_callback :: proc "c" (window: glfw.WindowHandle, width: i32, height: i32) {
	context = engine.callback_context
	resize_framebuffer(NS.Float(width), NS.Float(height))
}

mouse_callback :: proc "c" (window: glfw.WindowHandle, xpos: f64, ypos: f64) {
	context = engine.callback_context

	if engine.first_mouse {
		engine.last_mouse_x = xpos
		engine.last_mouse_y = ypos
		engine.first_mouse = false
	}

	xoffset := xpos - engine.last_mouse_x
	yoffset := ypos - engine.last_mouse_y
	engine.last_mouse_x = xpos
	engine.last_mouse_y = ypos

	engine.camera_yaw += f32(xoffset) * mouse_sensitivity
	engine.camera_pitch += f32(yoffset) * mouse_sensitivity

	if engine.camera_pitch > math.PI / 2 - 0.01 {
		engine.camera_pitch = math.PI / 2 - 0.01
	}
	if engine.camera_pitch < -math.PI / 2 + 0.01 {
		engine.camera_pitch = -math.PI / 2 + 0.01
	}
}

process_camera_input :: proc() {
	forward := [3]f32 {
		math.sin_f32(engine.camera_yaw) * math.cos_f32(engine.camera_pitch),
		-math.sin_f32(engine.camera_pitch),
		-math.cos_f32(engine.camera_yaw) * math.cos_f32(engine.camera_pitch),
	}
	right := [3]f32{math.cos_f32(engine.camera_yaw), 0, math.sin_f32(engine.camera_yaw)}

	if glfw.GetKey(engine.glfw_window, glfw.KEY_W) == glfw.PRESS {
		engine.camera_pos += forward * camera_speed
	}
	if glfw.GetKey(engine.glfw_window, glfw.KEY_S) == glfw.PRESS {
		engine.camera_pos -= forward * camera_speed
	}
	if glfw.GetKey(engine.glfw_window, glfw.KEY_A) == glfw.PRESS {
		engine.camera_pos -= right * camera_speed
	}
	if glfw.GetKey(engine.glfw_window, glfw.KEY_D) == glfw.PRESS {
		engine.camera_pos += right * camera_speed
	}
	if glfw.GetKey(engine.glfw_window, glfw.KEY_SPACE) == glfw.PRESS {
		engine.camera_pos.y += camera_speed
	}
	if glfw.GetKey(engine.glfw_window, glfw.KEY_LEFT_SHIFT) == glfw.PRESS {
		engine.camera_pos.y -= camera_speed
	}
	if glfw.GetKey(engine.glfw_window, glfw.KEY_ESCAPE) == glfw.PRESS {
		glfw.SetWindowShouldClose(engine.glfw_window, true)
		// panic("escape pressed") // FIXME: temporary!
	}

	v_key_state := glfw.GetKey(engine.glfw_window, glfw.KEY_V)
	if v_key_state == glfw.PRESS && engine.last_v_key_state == glfw.RELEASE {
		engine.vertices_mode = !engine.vertices_mode
	}
	engine.last_v_key_state = v_key_state
}

create_depth_and_msaa_textures :: proc() {
	{
		desc := NS.new(MTL.TextureDescriptor)
		defer desc->release()
		desc->setTextureType(.Type2DMultisample)
		desc->setPixelFormat(.BGRA8Unorm)
		desc->setWidth(NS.UInteger(engine.metal_layer->drawableSize().width))
		desc->setHeight(NS.UInteger(engine.metal_layer->drawableSize().height))
		desc->setSampleCount(sample_count)
		desc->setUsage({.RenderTarget})

		engine.msaa_render_target_texture = engine.device->newTexture(desc)
	}

	{
		desc := NS.new(MTL.TextureDescriptor)
		defer desc->release()
		desc->setTextureType(.Type2DMultisample)
		desc->setPixelFormat(.Depth32Float)
		desc->setWidth(NS.UInteger(engine.metal_layer->drawableSize().width))
		desc->setHeight(NS.UInteger(engine.metal_layer->drawableSize().height))
		desc->setUsage({.RenderTarget})
		desc->setSampleCount(sample_count)

		engine.depth_texture = engine.device->newTexture(desc)
	}
}

sample_count :: 4

create_render_pipeline :: proc() -> (err: ^NS.Error) {
	vertex_shader := engine.program_library->newFunctionWithName(NS.AT("vertexShader"))
	fragment_shader := engine.program_library->newFunctionWithName(NS.AT("fragmentShader"))
	assert(vertex_shader != nil)
	defer vertex_shader->release()
	assert(fragment_shader != nil)
	defer fragment_shader->release()

	{
		descriptor := NS.new(MTL.RenderPipelineDescriptor)
		assert(descriptor != nil)
		defer descriptor->release()
		descriptor->setLabel(NS.AT("Triangle Rendering Pipeline"))
		descriptor->setVertexFunction(vertex_shader)
		descriptor->setFragmentFunction(fragment_shader)
		descriptor->colorAttachments()->object(0)->setPixelFormat(
			engine.metal_layer->pixelFormat(),
		)
		descriptor->setSampleCount(sample_count)
		descriptor->setDepthAttachmentPixelFormat(.Depth32Float)

		engine.metal_render_PSO = engine.device->newRenderPipelineState(descriptor) or_return
	}

	{
		descriptor := NS.new(MTL.DepthStencilDescriptor)
		defer descriptor->release()
		descriptor->setDepthCompareFunction(.LessEqual)
		descriptor->setDepthWriteEnabled(true)
		engine.depth_stencil_state = engine.device->newDepthStencilState(descriptor)
	}

	{
		descriptor := NS.new(MTL.RenderPipelineDescriptor)
		assert(descriptor != nil)
		defer descriptor->release()
		descriptor->setLabel(NS.AT("Transparent Rendering Pipeline"))
		descriptor->setVertexFunction(vertex_shader)
		descriptor->setFragmentFunction(fragment_shader)
		color_attachment := descriptor->colorAttachments()->object(0)
		color_attachment->setPixelFormat(engine.metal_layer->pixelFormat())
		color_attachment->setBlendingEnabled(true)
		color_attachment->setRgbBlendOperation(.Add)
		color_attachment->setAlphaBlendOperation(.Add)
		color_attachment->setSourceRGBBlendFactor(.SourceAlpha)
		color_attachment->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
		color_attachment->setSourceAlphaBlendFactor(.One)
		color_attachment->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)
		descriptor->setSampleCount(sample_count)
		descriptor->setDepthAttachmentPixelFormat(.Depth32Float)

		engine.transparent_render_PSO = engine.device->newRenderPipelineState(descriptor) or_return
	}

	{
		descriptor := NS.new(MTL.DepthStencilDescriptor)
		defer descriptor->release()
		descriptor->setDepthCompareFunction(.LessEqual)
		descriptor->setDepthWriteEnabled(false)
		engine.transparent_depth_state = engine.device->newDepthStencilState(descriptor)
	}

	return
}

@(rodata)
square_vertices := [6]Vertex_Data {
	{{-0.5, -0.5, 0.5, 1}, {0, 0, 0, 0.0}},
	{{-0.5, 0.5, 0.5, 1}, {0, 1, 0, 0.0}},
	{{0.5, 0.5, 0.5, 1}, {1, 1, 0, 0.0}},
	{{-0.5, -0.5, 0.5, 1}, {0, 0, 0, 0.0}},
	{{0.5, 0.5, 0.5, 1}, {1, 1, 0, 0.0}},
	{{0.5, -0.5, 0.5, 1}, {1, 0, 0, 0.0}},
}

@(rodata)
cube_vertices := [8]Vertex_Data {
	{{-0.5, -0.5, 0.5, 1.0}, {0.0, 0.0, 0.0, 0.0}},
	{{0.5, -0.5, 0.5, 1.0}, {1.0, 0.0, 0.0, 0.0}},
	{{0.5, 0.5, 0.5, 1.0}, {1.0, 1.0, 0.0, 0.0}},
	{{-0.5, 0.5, 0.5, 1.0}, {0.0, 1.0, 0.0, 0.0}},
	{{0.5, -0.5, -0.5, 1.0}, {0.0, 0.0, 0.0, 0.0}},
	{{-0.5, -0.5, -0.5, 1.0}, {1.0, 0.0, 0.0, 0.0}},
	{{-0.5, 0.5, -0.5, 1.0}, {1.0, 1.0, 0.0, 0.0}},
	{{0.5, 0.5, -0.5, 1.0}, {0.0, 1.0, 0.0, 0.0}},
}

@(rodata)
cube_indices := [36]u16 {
	0,
	1,
	2,
	2,
	3,
	0,
	4,
	7,
	6,
	6,
	5,
	4,
	3,
	2,
	7,
	7,
	6,
	3,
	5,
	4,
	1,
	1,
	0,
	5,
	5,
	0,
	3,
	3,
	6,
	5,
	1,
	4,
	7,
	7,
	2,
	1,
}

program_source :: `
#include <metal_stdlib>
using namespace metal;

struct VertexData {
	float4 position;
	float4 textureCoordinateAndOverlay;
};

struct TransformationData {
	float4x4 modelMatrix;
	float4x4 viewMatrix;
	float4x4 perspectiveMatrix;
};

struct VertexOut {
	float4 position [[position]];
	float3 worldPos;
	float2 textureCoordinate;
	float textureLayer;
	float overlayTextureId;
};

vertex VertexOut vertexShader(uint vertexID [[vertex_id]],
		 constant VertexData* vertexData [[buffer(0)]],
		 constant TransformationData* transformationData [[buffer(1)]]) {
	VertexOut out;
	float4 worldPos = transformationData->modelMatrix * vertexData[vertexID].position;
	out.position = transformationData->perspectiveMatrix * transformationData->viewMatrix * worldPos;
	out.worldPos = worldPos.xyz;
	out.textureCoordinate = vertexData[vertexID].textureCoordinateAndOverlay.xy;
	out.textureLayer = vertexData[vertexID].textureCoordinateAndOverlay.z;
	out.overlayTextureId = vertexData[vertexID].textureCoordinateAndOverlay.w;
	return out;
}

struct AtlasInfo {
	float2 atlasSize;
	float2 imagePositions[10];
	float2 imageSizes[10];
	uint imageAnimated[10];
};

struct FogParams {
	float fogStart;
	float fogEnd;
};

fragment float4 fragmentShader(VertexOut in [[stage_in]],
						   texture2d<float> atlasTexture [[texture(0)]],
						   constant AtlasInfo* atlasInfo [[buffer(2)]],
						   constant float* time [[buffer(3)]],
						   constant float3* cameraPos [[buffer(4)]],
						   constant FogParams* fogParams [[buffer(5)]],
						   constant float* isUnderwater [[buffer(6)]]) {
	constexpr sampler textureSampler (mag_filter::nearest,
									min_filter::nearest);
	
	uint baseImageId = uint(in.textureLayer);
	float2 baseImagePos = atlasInfo->imagePositions[baseImageId];
	float2 baseImageSize = atlasInfo->imageSizes[baseImageId];
	
	float2 baseUV;
	if (baseImageId < 10 && atlasInfo->imageAnimated[baseImageId] != 0) {
		float frameHeight = 16.0;
		float totalHeight = baseImageSize.y;
		uint frameCount = uint(totalHeight / frameHeight);
		if (frameCount > 0) {
			float animTime = *time;
			animTime += in.worldPos.x * 0.1;
			animTime += in.worldPos.y * 0.1;
			animTime += in.worldPos.z * 0.1;
			float framesPerSecond = 8.0;
			uint currentFrame = uint(fmod(animTime * framesPerSecond , float(frameCount)));
			float frameStart = float(currentFrame) * frameHeight;
			baseUV.x = in.textureCoordinate.x * baseImageSize.x;
			baseUV.y = frameStart + in.textureCoordinate.y * frameHeight;
		} else {
			baseUV = in.textureCoordinate * baseImageSize;
		}
	} else {
		baseUV = in.textureCoordinate * baseImageSize;
	}
	
	float2 atlasUV = (baseImagePos + baseUV) / atlasInfo->atlasSize;
	float4 baseColor = atlasTexture.sample(textureSampler, atlasUV);
	
	float4 result = baseColor;
	
	float ao = 1.0;
	uint overlayImageId = uint(in.overlayTextureId);
	if (in.overlayTextureId < 0.0) {
		ao = 1.0 - (-in.overlayTextureId - 1.0) * 0.5;
	} else if (overlayImageId > 0 && overlayImageId < 10) {
		float2 overlayImagePos = atlasInfo->imagePositions[overlayImageId];
		float2 overlayImageSize = atlasInfo->imageSizes[overlayImageId];
		
		float2 overlayUV;
		if (atlasInfo->imageAnimated[overlayImageId] != 0) {
			float frameHeight = 16.0;
			float totalHeight = overlayImageSize.y;
			uint frameCount = uint(totalHeight / frameHeight);
			if (frameCount > 0) {
				float animTime = *time;
				float framesPerSecond = 8.0;
				float noise = in.worldPos.x * 7.13 + in.worldPos.z * 2.3 + in.worldPos.y * 1.7;
				uint currentFrame = uint(fmod(animTime * framesPerSecond + noise, float(frameCount)));
				float frameStart = float(currentFrame) * frameHeight;
				overlayUV.x = in.textureCoordinate.x * overlayImageSize.x;
				overlayUV.y = frameStart + in.textureCoordinate.y * frameHeight;
			} else {
				overlayUV = in.textureCoordinate * overlayImageSize;
			}
		} else {
			overlayUV = in.textureCoordinate * overlayImageSize;
		}
		
		float2 overlayAtlasUV = (overlayImagePos + overlayUV) / atlasInfo->atlasSize;
		float4 overlayColor = atlasTexture.sample(textureSampler, overlayAtlasUV);
		
		result.rgb = overlayColor.rgb * overlayColor.a + baseColor.rgb * (1.0 - overlayColor.a);
		result.a = max(baseColor.a, overlayColor.a);
	}

	float3 dpdx = dfdx(in.worldPos); // change in world pos when moving 1 pixel to the right
	float3 dpdy = dfdy(in.worldPos); // change in world pos when moving 1 pixel up
	float3 faceNormal = normalize(cross(dpdx, dpdy)); // normal of the face

	// Lambertian diffuse lighting with day/night cycle
	float animTime = *time;
	float dayCycleDuration = 10.0; // seconds for full day/night cycle
	float dayCycleProgress = fmod(animTime, dayCycleDuration) / dayCycleDuration;
	float sunAngle = dayCycleProgress * 2.0 * 3.14159265359; // 0 to 2*PI
	
	// Rotate light direction horizontally (around Y axis)
	// Sun moves from east to west, with vertical component for day/night
	float sunHeight = sin(sunAngle) * 0.5 + 0.3; // Varies between -0.2 and 0.8
	float sunHorizontalX = cos(sunAngle);
	float sunHorizontalZ = sin(sunAngle) * 0.3; // Slight offset for more interesting lighting
	float3 lightDir = normalize(float3(sunHorizontalX, -sunHeight, sunHorizontalZ));
	
	float ndotl = max(dot(faceNormal, lightDir), 0.0);
	
	// Normalize sun height for day/night cycle calculations (0.0 = night, 1.0 = day)
	float sunHeightNormalized = clamp((sunHeight + 0.2) / 1.0, 0.0, 1.0);
	
	// Ambient lighting varies with day/night cycle
	float dayAmbient = 0.4;
	float nightAmbient = 0.1;
	float ambient = mix(nightAmbient, dayAmbient, sunHeightNormalized);
	
	float directLightIntensity = sunHeightNormalized * sunHeightNormalized; // Quadratic falloff for smoother transition
	float diffuse = ambient + (1.0 - ambient) * ndotl * directLightIntensity;

	// Specular reflection (Blinn-Phong)
	float3 viewDir = normalize((*cameraPos) - in.worldPos);
	float3 halfDir = normalize(lightDir + viewDir);
	float ndoth = max(dot(faceNormal, halfDir), 0.0);
	float specularPower = 64.0;
	float specularIntensity = pow(ndoth, specularPower);
	float specular = specularIntensity * directLightIntensity;

	float shade = diffuse + specular;
	result.rgb = result.rgb * min(shade, 1.0) * ao;

	// Fog with day/night cycle colors
	float dayFogR = 0.5;
	float dayFogG = 0.6;
	float dayFogB = 0.7;
	float3 dayFogColor = float3(dayFogR, dayFogG, dayFogB);
	
	float nightFogR = 0.1;
	float nightFogG = 0.1;
	float nightFogB = 0.2;
	float3 nightFogColor = float3(nightFogR, nightFogG, nightFogB);
	
	// Interpolate fog color based on sun height (day/night cycle)
	float3 fogColor = mix(nightFogColor, dayFogColor, sunHeightNormalized);
	
	float fogStart = fogParams->fogStart;
	float fogEnd = fogParams->fogEnd;
	float3 cameraPosVec = *cameraPos;
	float fogDistance = length(in.worldPos - cameraPosVec);
	float linearFogFactor = clamp((fogEnd - fogDistance) / (fogEnd - fogStart), 0.0, 1.0);
	float fogFactor = linearFogFactor * linearFogFactor;
	
	result.rgb = mix(fogColor, result.rgb, fogFactor);
	
	if (*isUnderwater > 0.5) {
		float3 underwaterColor = float3(0.0, 0.2, 0.4);
		result.rgb = mix(result.rgb, underwaterColor, 0.7);
	}
	
	// if (result.a < 1.0) {
	// 	result.a = 0.9;
	// }
	return result;
}
`

metal_main :: proc() -> (err: ^NS.Error) {
	engine.callback_context = context

	engine.device = MTL.CreateSystemDefaultDevice()
	defer engine.device->release()

	// GLFW window setup
	glfw.Init()
	defer glfw.Terminate()
	glfw.WindowHint(glfw.CLIENT_API, glfw.NO_API)
	engine.glfw_window = glfw.CreateWindow(800, 600, "Metal Engine", nil, nil)
	assert(engine.glfw_window != nil, "Failed to create GLFW window")
	glfw.SetFramebufferSizeCallback(engine.glfw_window, framebuffer_size_callback)
	glfw.SetCursorPosCallback(engine.glfw_window, mouse_callback)
	glfw.SetInputMode(engine.glfw_window, glfw.CURSOR, glfw.CURSOR_DISABLED)

	// Metal setup
	engine.metal_drawable = engine.metal_layer->nextDrawable()
	engine.metal_window = glfw.GetCocoaWindow(engine.glfw_window)
	engine.metal_layer = CA.MetalLayer.layer()
	engine.metal_layer->setDevice(engine.device)
	engine.metal_layer->setPixelFormat(.BGRA8Unorm)
	{
		width, height := glfw.GetFramebufferSize(engine.glfw_window)
		engine.metal_layer->setDrawableSize(NS.Size{NS.Float(width), NS.Float(height)})
	}

	engine.metal_window->contentView()->setLayer(engine.metal_layer)
	// engine.metal_window->setOpaque(true)
	// engine.metal_window->setBackgroundColor(nil)
	engine.metal_window->contentView()->setWantsLayer(true)

	engine.command_queue = engine.device->newCommandQueue()

	compile_options := NS.new(MTL.CompileOptions)
	defer compile_options->release()

	engine.square_vertex_buffer = engine.device->newBufferWithSlice(square_vertices[:], {})
	assert(engine.square_vertex_buffer != nil, "Failed to create vertex buffer")

	engine.cube_vertex_buffer = engine.device->newBufferWithSlice(cube_vertices[:], {})
	assert(engine.cube_vertex_buffer != nil, "Failed to create vertex buffer")

	engine.cube_index_buffer = engine.device->newBufferWithSlice(cube_indices[:], {})
	assert(engine.cube_index_buffer != nil, "Failed to create index buffer")

	// test_chunk: Chunk
	// chunk_init_terrain(&test_chunk, {0, 0})
	// engine.chunks[{0, 0}] = test_chunk

	// engine.transformation_buffer = engine.device->newBufferWithLength(
	// 	size_of(Transformation_Data),
	// 	{},
	// )
	// assert(engine.transformation_buffer != nil, "Failed to create transform buffer")
	// defer engine.transformation_buffer->release()

	buffer_contents := (^Vertex_Data)(raw_data(engine.square_vertex_buffer->contents()))

	engine.atlas_texture, engine.atlas_info_buffer = make_atlas(
		engine.command_queue,
		engine.device,
	) or_return

	time_initial: f32 = 0.0
	time_slice := mem.slice_ptr(cast(^u8)&time_initial, size_of(f32))
	engine.time_buffer = engine.device->newBufferWithBytes(time_slice, {})
	assert(engine.time_buffer != nil, "Failed to create time buffer")

	camera_pos_initial: [3]f32 = {0, 0, 0}
	camera_pos_slice := mem.slice_ptr(cast(^u8)&camera_pos_initial, size_of([3]f32))
	engine.camera_pos_buffer = engine.device->newBufferWithBytes(camera_pos_slice, {})
	assert(engine.camera_pos_buffer != nil, "Failed to create camera pos buffer")

	fog_params_initial := struct {
		fog_start: f32,
		fog_end:   f32,
	} {
		fog_start = 0.0,
		fog_end   = 0.0,
	}
	fog_params_slice := mem.slice_ptr(cast(^u8)&fog_params_initial, size_of(fog_params_initial))
	engine.fog_params_buffer = engine.device->newBufferWithBytes(fog_params_slice, {})
	assert(engine.fog_params_buffer != nil, "Failed to create fog params buffer")

	is_underwater_initial: f32 = 0.0
	is_underwater_slice := mem.slice_ptr(cast(^u8)&is_underwater_initial, size_of(f32))
	engine.is_underwater_buffer = engine.device->newBufferWithBytes(is_underwater_slice, {})
	assert(engine.is_underwater_buffer != nil, "Failed to create is underwater buffer")

	engine.program_library = engine.device->newLibraryWithSource(
		NS.AT(program_source),
		compile_options,
	) or_return
	create_render_pipeline() or_return

	create_depth_and_msaa_textures()
	create_render_pass_descriptor()

	engine.camera_pos = {0, CHUNK_HEIGHT - CHUNK_HEIGHT / 3, 0}
	engine.camera_yaw = 0
	engine.camera_pitch = 0
	engine.first_mouse = true
	engine.vertices_mode = false
	engine.last_v_key_state = glfw.RELEASE

	for !glfw.WindowShouldClose(engine.glfw_window) {
		NS.scoped_autoreleasepool()
		process_camera_input()
		update_chunks()

		current_time := f32(glfw.GetTime())
		time_ptr := cast(^f32)(raw_data(engine.time_buffer->contents()))
		time_ptr^ = current_time

		camera_pos_ptr := cast(^[3]f32)(raw_data(engine.camera_pos_buffer->contents()))
		camera_pos_ptr^ = engine.camera_pos

		camera_world_x := int(engine.camera_pos.x)
		camera_world_y := int(engine.camera_pos.y)
		camera_world_z := int(engine.camera_pos.z)
		cube_at_camera, ok := world_get_cube(camera_world_x, camera_world_y, camera_world_z)
		is_underwater: f32 = 0.0
		if ok && cube_at_camera == .Water {
			is_underwater = 1.0
		}
		is_underwater_ptr := cast(^f32)(raw_data(engine.is_underwater_buffer->contents()))
		is_underwater_ptr^ = is_underwater

		viewable_radius_blocks := f32(viewable_radius_in_chunks * CHUNK_WIDTH)
		fog_params_ptr := cast(^struct {
			fog_start: f32,
			fog_end:   f32,
		})(raw_data(engine.fog_params_buffer->contents()))
		// fog_params_ptr.fog_start = viewable_radius_blocks * 0.1
		fog_params_ptr.fog_start = 0
		fog_params_ptr.fog_end = viewable_radius_blocks * 0.9

		// Update sky color based on day/night cycle
		day_cycle_duration: f32 = 10.0
		day_cycle_progress := math.mod_f32(current_time, day_cycle_duration) / day_cycle_duration
		sun_angle := day_cycle_progress * 2.0 * math.PI
		sun_height := math.sin_f32(sun_angle) * 0.5 + 0.3
		sun_height_normalized := math.clamp((sun_height + 0.2) / 1.0, 0.0, 1.0)

		day_fog_color := [3]f32{0.5, 0.6, 0.7}
		night_fog_color := [3]f32{0.1, 0.1, 0.2}
		sky_color := [3]f32 {
			night_fog_color[0] + (day_fog_color[0] - night_fog_color[0]) * sun_height_normalized,
			night_fog_color[1] + (day_fog_color[1] - night_fog_color[1]) * sun_height_normalized,
			night_fog_color[2] + (day_fog_color[2] - night_fog_color[2]) * sun_height_normalized,
		}
		engine.render_pass_descriptor->colorAttachments()->object(0)->setClearColor(
		{f64(sky_color[0]), f64(sky_color[1]), f64(sky_color[2]), 1.0},
		)

		engine.metal_drawable = engine.metal_layer->nextDrawable()
		draw()
		glfw.PollEvents()
		free_all(context.temp_allocator)
		for do thread.pool_pop_done(&thread_pool) or_break
	}

	return
}

draw :: proc() {
	send_render_command()
}

send_render_command :: proc() {
	command_buffer := engine.command_queue->commandBuffer()

	update_render_pass_descriptor()
	render_command_encoder := command_buffer->renderCommandEncoderWithDescriptor(
		engine.render_pass_descriptor,
	)
	encode_render_command(render_command_encoder)
	render_command_encoder->endEncoding()

	command_buffer->presentDrawable(engine.metal_drawable)
	command_buffer->commit()
	command_buffer->waitUntilCompleted()
}

create_render_pass_descriptor :: proc() {
	engine.render_pass_descriptor = NS.new(MTL.RenderPassDescriptor)

	colorAttachment := engine.render_pass_descriptor->colorAttachments()->object(0)
	depthAttachment := engine.render_pass_descriptor->depthAttachment()

	colorAttachment->setTexture(engine.msaa_render_target_texture)
	colorAttachment->setResolveTexture(engine.metal_drawable->texture())
	colorAttachment->setLoadAction(.Clear)
	colorAttachment->setClearColor({0.5, 0.6, 0.7, 1})
	colorAttachment->setStoreAction(.MultisampleResolve)

	depthAttachment->setTexture(engine.depth_texture)
	depthAttachment->setLoadAction(.Clear)
	depthAttachment->setStoreAction(.DontCare)
	depthAttachment->setClearDepth(1)
}

update_render_pass_descriptor :: proc() {
	engine.render_pass_descriptor->colorAttachments()->object(0)->setTexture(
		engine.msaa_render_target_texture,
	)
	engine.render_pass_descriptor->colorAttachments()->object(0)->setResolveTexture(
		engine.metal_drawable->texture(),
	)
	engine.render_pass_descriptor->depthAttachment()->setTexture(engine.depth_texture)
}

resize_framebuffer :: proc(width, height: NS.Float) {
	engine.metal_layer->setDrawableSize({width, height})
	if engine.msaa_render_target_texture != nil {
		engine.msaa_render_target_texture->release()
		engine.msaa_render_target_texture = nil
	}
	if engine.depth_texture != nil {
		engine.depth_texture->release()
		engine.depth_texture = nil
	}
	create_depth_and_msaa_textures()
	engine.metal_drawable = engine.metal_layer->nextDrawable()
	update_render_pass_descriptor()
}

encode_render_command :: proc(render_command_encoder: ^MTL.RenderCommandEncoder) {
	forward := [3]f32 {
		math.sin_f32(engine.camera_yaw) * math.cos_f32(engine.camera_pitch),
		-math.sin_f32(engine.camera_pitch),
		-math.cos_f32(engine.camera_yaw) * math.cos_f32(engine.camera_pitch),
	}
	right := [3]f32{math.cos_f32(engine.camera_yaw), 0, math.sin_f32(engine.camera_yaw)}
	up := linalg.cross(right, forward)

	target := engine.camera_pos + forward

	view_matrix := linalg.matrix4_look_at_f32(engine.camera_pos, target, up)

	render_command_encoder->setFrontFacingWinding(.CounterClockwise)
	render_command_encoder->setCullMode(.Back)
	if engine.vertices_mode {
		render_command_encoder->setTriangleFillMode(.Lines)
	} else {
		render_command_encoder->setTriangleFillMode(.Fill)
	}
	update_transform :: proc(chunk: ^Chunk, view_matrix: matrix[4, 4]f32) {
		translation_matrix := linalg.matrix4_translate_f32(
			{f32(chunk.x * CHUNK_WIDTH), 0, f32(chunk.y * CHUNK_WIDTH)},
		)
		model_matrix := translation_matrix
		aspect_ratio := f32(engine.metal_layer->frame().width / engine.metal_layer->frame().height)
		fov := f32(90 * (math.PI / 180))
		near_z := f32(0.1)
		far_z := f32(1000)
		perspective_matrix := matrix_perspective_right_hand(fov, aspect_ratio, near_z, far_z)
		transform_data: Transformation_Data = {model_matrix, view_matrix, perspective_matrix}
		assert(chunk.transform_buffer != nil, "Transform buffer is nil")
		mem.copy(
			raw_data(chunk.transform_buffer->contents()),
			&transform_data,
			size_of(Transformation_Data),
		)
	}

	render_command_encoder->setRenderPipelineState(engine.metal_render_PSO)
	render_command_encoder->setDepthStencilState(engine.depth_stencil_state)

	for _, &chunk in engine.chunks {
		if !sync.atomic_load(&chunk.mesh_done) {
			continue
		}

		update_transform(chunk, view_matrix)

		if chunk.opaque_vertex_buffer != nil &&
		   chunk.index_buffer != nil &&
		   chunk.index_count > 0 {
			render_chunk(
				chunk.transform_buffer,
				render_command_encoder,
				chunk.opaque_vertex_buffer,
				chunk.index_buffer,
				chunk.index_count,
			)
		}
	}

	render_command_encoder->setRenderPipelineState(engine.transparent_render_PSO)
	render_command_encoder->setDepthStencilState(engine.transparent_depth_state)

	for _, &chunk in engine.chunks {
		if !sync.atomic_load(&chunk.mesh_done) {
			continue
		}

		if chunk.transparent_vertex_buffer == nil ||
		   chunk.transparent_index_buffer == nil ||
		   chunk.transparent_index_count == 0 {
			continue
		}

		render_chunk(
			chunk.transform_buffer,
			render_command_encoder,
			chunk.transparent_vertex_buffer,
			chunk.transparent_index_buffer,
			chunk.transparent_index_count,
		)
	}
}

matrix_perspective_right_hand :: proc(
	fovy_radians: f32,
	aspect: f32,
	near_z: f32,
	far_z: f32,
) -> matrix[4, 4]f32 {
	ys := 1.0 / math.tan_f32(fovy_radians * 0.5)
	xs := ys / aspect
	zs := far_z / (near_z - far_z)
	return matrix[4, 4]f32{
		xs, 0, 0, 0,
		0, ys, 0, 0,
		0, 0, zs, near_z * zs,
		0, 0, -1, 0,
	}
}

THREAD_POOL_THREADS :: 8
MAX_TASKS :: THREAD_POOL_THREADS * 2

thread_pool: thread.Pool

main :: proc() {
	context.logger = log.create_console_logger()
	log.info("Hello, World!")

	thread.pool_init(&thread_pool, context.allocator, THREAD_POOL_THREADS)
	defer thread.pool_destroy(&thread_pool)
	thread.pool_start(&thread_pool)

	err := metal_main()
	if err != nil {
		fmt.eprintln(err->localizedDescription()->odinString())
		os.exit(1)
	}
}

TERRAIN_MIN_HEIGHT :: 1
TERRAIN_MAX_HEIGHT :: CHUNK_HEIGHT
SEA_LEVEL :: TERRAIN_MAX_HEIGHT / 4

// Chunk_Biome :: enum u8 {
// }

// chunk_biome :: proc(chunk_pos: Chunk_Pos) -> Biome { // TODO:
// }

viewable_radius_in_chunks := 20
viewable_radius_in_chunks_sq := viewable_radius_in_chunks * viewable_radius_in_chunks

distance_squared_2d :: proc(a, b: [2]$T) -> f32 {
	dx := f32(a.x - b.x)
	dy := f32(a.y - b.y)
	return dx * dx + dy * dy
}

chunk_pos_distance :: proc(a, b: Chunk_Pos) -> f32 {
	return distance_squared_2d([2]f32{f32(a.x), f32(a.y)}, [2]f32{f32(b.x), f32(b.y)})
}

fbm_noise :: proc(seed: i64, pos: [2]f64, octaves: int, frequency: f64, persistence: f64) -> f64 {
	value: f64 = 0.0
	amplitude: f64 = 1.0
	max_value: f64 = 0.0
	freq := frequency

	for i in 0 ..< octaves {
		value += f64(noise.noise_2d(seed + i64(i), pos * freq)) * amplitude
		max_value += amplitude
		freq *= 2.0
		amplitude *= persistence
	}

	return value / max_value
}

chunk_generate_terrain :: proc(chunk: ^Chunk, chunk_pos: Chunk_Pos) {
	if sync.atomic_load(&chunk.terrain_done) {
		log.errorf("Tried to generate terrain that was already generated: %v", chunk_pos)
		return
	}

	chunk_init_empty(chunk, chunk_pos)
	seed: i64 = 123

	height_scale := 0.008
	temperature_scale := 0.005
	moisture_scale := 0.015
	roughness_scale := 0.025

	for y in 0 ..< CHUNK_WIDTH do for x in 0 ..< CHUNK_WIDTH {
		world_x := f64(chunk.x * CHUNK_WIDTH + x)
		world_z := f64(chunk.y * CHUNK_WIDTH + y)

		height_noise := fbm_noise(seed, {world_x, world_z}, 6, height_scale, 0.5)
		temperature_noise := fbm_noise(seed + 5000, {world_x, world_z}, 4, temperature_scale, 0.6)
		moisture_noise := fbm_noise(seed + 1000, {world_x, world_z}, 4, moisture_scale, 0.6)
		roughness_noise := fbm_noise(seed + 2000, {world_x, world_z}, 3, roughness_scale, 0.7)

		height_normalized := (height_noise + 1.0) * 0.5
		height_normalized = math.clamp(height_normalized, 0.0, 1.0)
		temperature := (temperature_noise + 1.0) * 0.5

		base_height_min := SEA_LEVEL - 20
		base_height_max := TERRAIN_MAX_HEIGHT
		base_height_range := base_height_max - base_height_min
		base_height := int(f32(base_height_min) + f32(height_normalized) * f32(base_height_range))

		roughness_offset := int(roughness_noise * 8.0)
		height := base_height + roughness_offset
		height = math.clamp(height, TERRAIN_MIN_HEIGHT, TERRAIN_MAX_HEIGHT)

		stone_height := height - 3 - int(moisture_noise * 2.0)
		dirt_height := height - 1

		if stone_height > 0 {
			chunk_set_vertical_run(chunk, x, y, 0, stone_height, .Stone)
		}
		if dirt_height > stone_height {
			chunk_set_vertical_run(chunk, x, y, stone_height, dirt_height, .Dirt)
		}

		biome_height := f32(height) / f32(TERRAIN_MAX_HEIGHT)

		if height < SEA_LEVEL {
			chunk_set_vertical_run(chunk, x, y, dirt_height, height, .Sand)
			chunk_set_vertical_run(chunk, x, y, height, SEA_LEVEL, .Water)
		} else if temperature < 0.35 {
			chunk_set_vertical_run(chunk, x, y, dirt_height, height, .Snow)
		} else if biome_height < 0.3 {
			chunk_set_vertical_run(chunk, x, y, dirt_height, height, .Sand)
		} else {
			chunk_set_vertical_run(chunk, x, y, dirt_height, height, .Grass)
		}
	}

	sync.atomic_store(&chunk.terrain_done, true)

	// for delta in chunk_pos_neighbour_deltas {
	// 	neighbour_pos := chunk.pos + delta
	// 	neighbour := engine.chunks[neighbour_pos] or_continue
	// 	// if !sync.atomic_load(&neighbour.terrain_done) do continue
	// 	// FIXME: use .threads_count

	// 	// if sync.mutex_try_lock(&neighbour.mutex) {
	// 	// 	sync.atomic_store(&neighbour.mesh_done, false)
	// 	// 	sync.mutex_unlock(&neighbour.mutex)
	// 	// }
	// 	// sync.atomic_store(&neighbour.mesh_done, false) // FIXME: sussy
	// }
}

world_pos_to_chunk_pos :: proc(world_pos: [3]f32) -> Chunk_Pos {
	return {int(world_pos.x / CHUNK_WIDTH), int(world_pos.z / CHUNK_WIDTH)}
}

update_chunks :: proc() {
	Chunk_Candidate :: struct {
		pos:      Chunk_Pos,
		distance: f32,
		mesh:     bool,
	}

	candidates := make([dynamic]Chunk_Candidate, context.temp_allocator)
	player_visible_range_sq := f32(viewable_radius_in_chunks * viewable_radius_in_chunks)

	// TODO: use Chunk_Pos radius based iteration rather than distance comparison (redundant, slow)
	for chunk_y in -viewable_radius_in_chunks ..= viewable_radius_in_chunks {
		for chunk_x in -viewable_radius_in_chunks ..= viewable_radius_in_chunks {
			chunk_pos := world_pos_to_chunk_pos(
				{
					engine.camera_pos.x + f32(chunk_x * CHUNK_WIDTH),
					0,
					engine.camera_pos.z + f32(chunk_y * CHUNK_WIDTH),
				},
			)

			chunk, exists := engine.chunks[chunk_pos]
			distance_sq := chunk_pos_distance(chunk_pos, world_pos_to_chunk_pos(engine.camera_pos))
			if distance_sq > player_visible_range_sq do continue

			if !exists {
				append(&candidates, Chunk_Candidate{chunk_pos, distance_sq, false})
			} else {
				if !sync.atomic_load(&chunk.terrain_done) do continue
				if sync.atomic_load(&chunk.mesh_done) do continue

				if sync.atomic_load(&chunk.threads_count) > 0 do continue

				// if chunk_pos == {2, 0} {
				// }
				// if sync.mutex_try_lock(&chunk.mutex) {
				// 	sync.mutex_unlock(&chunk.mutex)
				// 	continue // the chunk is being currently processed by another thread - we don't want to start two tasks for rendering the same chunk, they will cause flickering and become recreated forever
				// }

				append(&candidates, Chunk_Candidate{chunk_pos, distance_sq, true})
			}
		}
	}

	if thread.pool_num_outstanding(&thread_pool) > MAX_TASKS {
		log.warnf(
			"Thread pool is overloaded: %v tasks outstanding, %v tasks allowed",
			thread.pool_num_outstanding(&thread_pool),
			MAX_TASKS,
		)
	}

	if len(candidates) > 0 {
		slice.sort_by(candidates[:], proc(a, b: Chunk_Candidate) -> bool {
			return a.distance < b.distance
		})

		for candidate in candidates {
			if thread.pool_num_outstanding(&thread_pool) >= MAX_TASKS do break
			if !candidate.mesh {
				chunk_pos := new(Chunk_Pos)
				chunk_pos^ = candidate.pos

				chunk := new_clone(Chunk{pos = candidate.pos})
				engine.chunks[candidate.pos] = chunk

				sync.atomic_add(&chunk.threads_count, 1)
				sync.mutex_try_lock(&chunk.mutex) or_continue // FIXME: lock should be inside the task proc. what we should do here is INCREMENT .threads_count, decrement it in the task proc, and check it in the candidate collection loop (instead of trying to lock the mutex) to see if the chunk is currently available. ALTERNATIVE: use a bool instead of a counter, since only 1 non-main thread should be able to process a chunk at a time.

				task_proc :: proc(task: thread.Task) {
					context.logger = log.create_console_logger()
					chunk := cast(^Chunk)(task.data)
					defer sync.mutex_unlock(&chunk.mutex)
					defer sync.atomic_sub(&chunk.threads_count, 1)

					// // TODO: BAD IDEA, leads to missing hcunks
					// dist := chunk_pos_distance(chunk.pos, world_pos_to_chunk_pos(engine.camera_pos))
					// if dist > f32(viewable_radius_in_chunks_sq) {
					// 	log.warnf(
					// 		"Skipping generation of terrain for chunk %v because it is out of viewable radius",
					// 		chunk.pos,
					// 	)
					// 	return
					// }

					chunk_generate_terrain(chunk, chunk.pos)
					// log.infof("Generated terrain for chunk %v", chunk.pos)

				}

				thread.pool_add_task(&thread_pool, context.allocator, task_proc, chunk)
				// break // TODO: temporary?
			} else {
				chunk := engine.chunks[candidate.pos]
				sync.atomic_add(&chunk.threads_count, 1)
				sync.mutex_try_lock(&chunk.mutex) or_continue

				task_proc :: proc(task: thread.Task) {
					context.logger = log.create_console_logger()
					chunk := cast(^Chunk)(task.data)
					defer sync.mutex_unlock(&chunk.mutex)
					defer sync.atomic_sub(&chunk.threads_count, 1)

					// // TODO: BAD IDEA, leads to missing hcunks
					// dist := chunk_pos_distance(chunk.pos, world_pos_to_chunk_pos(engine.camera_pos))
					// if dist > f32(viewable_radius_in_chunks_sq) {
					// 	log.warnf(
					// 		"Skipping regeneration of mesh for chunk %v because it is out of viewable radius",
					// 		chunk.pos,
					// 	)
					// 	return
					// }

					chunk_regenerate_mesh(chunk)
					// log.infof("Regenerated mesh for chunk: %v", chunk.pos)
				}

				thread.pool_add_task(&thread_pool, context.allocator, task_proc, chunk)
			}
		}
	}

	// if len(regenerate_mesh_candidates) > 0 {
	// 	slice.sort_by(regenerate_mesh_candidates[:], proc(a, b: Chunk_Candidate) -> bool {
	// 		return a.distance < b.distance
	// 	})

	// 	for candidate in regenerate_mesh_candidates {
	// 		if thread.pool_num_outstanding(&thread_pool) >= THREAD_POOL_THREADS do break

	// 		chunk := engine.chunks[candidate.pos]
	// 		sync.mutex_try_lock(&chunk.mutex) or_continue

	// 		task_proc :: proc(task: thread.Task) {
	// 			context.logger = log.create_console_logger()
	// 			chunk := cast(^Chunk)(task.data)
	// 			defer sync.mutex_unlock(&chunk.mutex)

	// 			// // TODO: BAD IDEA, leads to missing hcunks
	// 			// dist := chunk_pos_distance(chunk.pos, world_pos_to_chunk_pos(engine.camera_pos))
	// 			// if dist > f32(viewable_radius_in_chunks_sq) {
	// 			// 	log.warnf(
	// 			// 		"Skipping regeneration of mesh for chunk %v because it is out of viewable radius",
	// 			// 		chunk.pos,
	// 			// 	)
	// 			// 	return
	// 			// }

	// 			chunk_regenerate_mesh(chunk)
	// 			log.infof("Regenerated mesh for chunk: %v", chunk.pos)
	// 		}

	// 		thread.pool_add_task(&thread_pool, context.allocator, task_proc, chunk)
	// 		// break // TODO: temporary?
	// 	}
	// }

	// FIXME: uncomment
	for chunk_pos, &chunk in engine.chunks {
		distance_sq := chunk_pos_distance(chunk_pos, world_pos_to_chunk_pos(engine.camera_pos))
		if distance_sq > (player_visible_range_sq + 10) && sync.atomic_load(&chunk.terrain_done) {
			sync.mutex_try_lock(&chunk.mutex) or_continue
			delete_key(&engine.chunks, chunk_pos)
			chunk_destroy(chunk)
			// log.infof("Unloaded chunk %v", chunk_pos)
		}
	}
}

// TODO:
// const Vertex cubeVertices[] = {
//     // Front face (red)
//     {{-0.5f, -0.5f,  0.5f}, {1.0f, 0.0f, 0.0f, 1.0f}},
//     {{ 0.5f, -0.5f,  0.5f}, {1.0f, 0.0f, 0.0f, 1.0f}},
//     {{ 0.5f,  0.5f,  0.5f}, {1.0f, 0.0f, 0.0f, 1.0f}},
//     {{-0.5f,  0.5f,  0.5f}, {1.0f, 0.0f, 0.0f, 1.0f}},
//     // Back face (green)
//     {{-0.5f, -0.5f, -0.5f}, {0.0f, 1.0f, 0.0f, 1.0f}},
//     {{ 0.5f, -0.5f, -0.5f}, {0.0f, 1.0f, 0.0f, 1.0f}},
//     {{ 0.5f,  0.5f, -0.5f}, {0.0f, 1.0f, 0.0f, 1.0f}},
//     {{-0.5f,  0.5f, -0.5f}, {0.0f, 1.0f, 0.0f, 1.0f}},
// };

// const uint16_t cubeIndices[] = {
//     0, 1, 2, 2, 3, 0, // Front
//     1, 5, 6, 6, 2, 1, // Right
//     5, 4, 7, 7, 6, 5, // Back
//     4, 0, 3, 3, 7, 4, // Left
//     3, 2, 6, 6, 7, 3, // Top
//     4, 5, 1, 1, 0, 4  // Bottom
// };


// TODO:
// struct Uniforms {
//     float4x4 modelViewProjectionMatrix;
// };

cube_opaque :: proc(cube: Cube_Kind) -> bool {
	return cube != .Water
}

cube_sprite :: proc(cube: Cube_Kind) -> bool {
	return(
		cube == .Bush ||
		cube == .Bluebell ||
		cube == .Dandelion ||
		cube == .Rose ||
		cube == .Lavender \
	)
}

cube_shadow :: proc(cube: Cube_Kind) -> bool {
	if cube_sprite(cube) do return false
	if cube == .Cloud do return false
	return true
}

cube_shadowed :: proc(cube: Cube_Kind) -> bool {
	return cube != .Cloud
}

cube_occluded :: proc(cube: Cube_Kind) -> bool {
	return cube != .Cloud
}

cube_solid :: proc(cube: Cube_Kind) -> bool {
	if cube_sprite(cube) do return false
	if cube == .Air || cube == .Water do return false
	return true
}

Direction :: enum u8 {
	East,
	West,
	North,
	South,
	Up,
	Down,
}

@(rodata)
directions: [Direction][3]int = {
	.North = {0, 0, 1},
	.South = {0, 0, -1},
	.East  = {1, 0, 0},
	.West  = {-1, 0, 0},
	.Up    = {0, 1, 0},
	.Down  = {0, -1, 0},
}

@(rodata)
cube_texture_indices: [Cube_Kind][Direction]int = {
	.Air = {.East = 0, .West = 0, .North = 0, .South = 0, .Up = 0, .Down = 0},
	.Stone = {.East = 4, .West = 4, .North = 4, .South = 4, .Up = 4, .Down = 4},
	.Dirt = {.East = 3, .West = 3, .North = 3, .South = 3, .Up = 3, .Down = 3},
	.Grass = {.East = 2, .West = 2, .North = 2, .South = 2, .Up = 1, .Down = 3},
	.Water = {.East = 16, .West = 16, .North = 16, .South = 16, .Up = 16, .Down = 16},
	.Sand = {.East = 5, .West = 5, .North = 5, .South = 5, .Up = 5, .Down = 5},
	.Snow = {.East = 6, .West = 6, .North = 6, .South = 6, .Up = 6, .Down = 6},
	.Log = {.East = 8, .West = 8, .North = 8, .South = 8, .Up = 7, .Down = 7},
	.Leaves = {.East = 10, .West = 10, .North = 10, .South = 10, .Up = 10, .Down = 10},
	.Cloud = {.East = 9, .West = 9, .North = 9, .South = 9, .Up = 9, .Down = 9},
	.Bush = {.East = 15, .West = 15, .North = 15, .South = 15, .Up = 15, .Down = 15},
	.Bluebell = {.East = 13, .West = 13, .North = 13, .South = 13, .Up = 13, .Down = 13},
	.Dandelion = {.East = 12, .West = 12, .North = 12, .South = 12, .Up = 12, .Down = 12},
	.Rose = {.East = 11, .West = 11, .North = 11, .South = 11, .Up = 11, .Down = 11},
	.Lavender = {.East = 14, .West = 14, .North = 14, .South = 14, .Up = 14, .Down = 14},
}

Cube_Kind :: enum u8 {
	Air,
	Stone,
	Dirt,
	Grass,
	Water,
	Sand,
	Snow,
	Log,
	Leaves,
	Cloud,
	Bush,
	Bluebell,
	Dandelion,
	Rose,
	Lavender,
}

Chunk_Pos :: distinct [2]int

Chunk :: struct {
	columns:                   [CHUNK_WIDTH][CHUNK_WIDTH]II_Tree(int, Cube_Kind),
	using pos:                 Chunk_Pos,
	opaque_vertex_buffer:      ^MTL.Buffer,
	index_buffer:              ^MTL.Buffer,
	index_count:               int,
	transparent_vertex_buffer: ^MTL.Buffer,
	transparent_index_buffer:  ^MTL.Buffer,
	transparent_index_count:   int,
	transform_buffer:          ^MTL.Buffer,
	terrain_done:              bool, // atomic
	mesh_done:                 bool, // atomic
	mutex:                     sync.Mutex,
	threads_count:             int, // atomic
}

// voxel_chunk_init :: proc(chunk: ^Voxel_Chunk, chunk_x, chunk_z: int) {
// 	chunk.x = chunk_x
// 	chunk.z = chunk_z
// 	for z in 0 ..< CHUNK_SIZE {
// 		for x in 0 ..< CHUNK_SIZE {
// 			chunk.columns[z][x].x = x
// 			chunk.columns[z][x].z = z
// 			chunk.columns[z][x].y_tree = ii_tree_make(int, Block_Type)
// 		}
// 	}
// }

chunk_destroy :: proc(chunk: ^Chunk) {
	for x in 0 ..< CHUNK_WIDTH do for z in 0 ..< CHUNK_WIDTH {
		ii_tree_destroy(&chunk.columns[z][x])
	}
	if chunk.opaque_vertex_buffer != nil {
		chunk.opaque_vertex_buffer->release()
		chunk.opaque_vertex_buffer = nil
	}
	if chunk.index_buffer != nil {
		chunk.index_buffer->release()
		chunk.index_buffer = nil
	}
	if chunk.transparent_vertex_buffer != nil {
		chunk.transparent_vertex_buffer->release()
		chunk.transparent_vertex_buffer = nil
	}
	if chunk.transparent_index_buffer != nil {
		chunk.transparent_index_buffer->release()
		chunk.transparent_index_buffer = nil
	}
	if chunk.transform_buffer != nil {
		chunk.transform_buffer->release()
		chunk.transform_buffer = nil
	}
	free(chunk)
}

chunk_set_vertical_run :: proc(chunk: ^Chunk, x, z: int, y_start, y_end: int, cube: Cube_Kind) {
	ii_tree_add(&chunk.columns[z][x], y_start, y_end, cube)
}

@(rodata)
chunk_pos_neighbour_deltas: [4]Chunk_Pos = {{-1, 0}, {1, 0}, {0, -1}, {0, 1}}

chunk_regenerate_mesh :: proc(chunk: ^Chunk) {
	for x in 0 ..< CHUNK_WIDTH do for z in 0 ..< CHUNK_WIDTH {
		ii_tree_index(&chunk.columns[z][x])
	}

	// // check if each neighbour exists in map and has terrain loaded
	// for delta in chunk_pos_neighbour_deltas {
	// 	neighbour_pos := chunk.pos + delta
	// 	neighbour, exists := engine.chunks[neighbour_pos]
	// 	if !exists {
	// 		log.errorf("Neighbour %v does not exist", neighbour_pos)
	// 		continue
	// 	}
	// 	if !neighbour.terrain_done do log.errorf("Neighbour %v does not have terrain loaded", neighbour_pos)
	// }

	opaque_vertices, opaque_indices, transparent_vertices, transparent_indices :=
		chunk_generate_verices_and_indices(chunk)
	defer delete(opaque_vertices)
	defer delete(opaque_indices)
	defer delete(transparent_vertices)
	defer delete(transparent_indices)

	if chunk.opaque_vertex_buffer != nil {
		chunk.opaque_vertex_buffer->release()
		chunk.opaque_vertex_buffer = nil
	}
	if chunk.index_buffer != nil {
		chunk.index_buffer->release()
		chunk.index_buffer = nil
	}
	if chunk.transparent_vertex_buffer != nil {
		chunk.transparent_vertex_buffer->release()
		chunk.transparent_vertex_buffer = nil
	}
	if chunk.transparent_index_buffer != nil {
		chunk.transparent_index_buffer->release()
		chunk.transparent_index_buffer = nil
	}

	if len(opaque_vertices) > 0 {
		chunk.opaque_vertex_buffer = engine.device->newBufferWithSlice(opaque_vertices[:], {})
	}
	if len(opaque_indices) > 0 {
		chunk.index_buffer = engine.device->newBufferWithSlice(opaque_indices[:], {})
		chunk.index_count = len(opaque_indices)
	} else {
		chunk.index_count = 0
	}

	if len(transparent_vertices) > 0 {
		chunk.transparent_vertex_buffer = engine.device->newBufferWithSlice(
			transparent_vertices[:],
			{},
		)
	}
	if len(transparent_indices) > 0 {
		chunk.transparent_index_buffer = engine.device->newBufferWithSlice(
			transparent_indices[:],
			{},
		)
		chunk.transparent_index_count = len(transparent_indices)
	} else {
		chunk.transparent_index_count = 0
	}

	// chunk.mesh_done = true // TODO:
	sync.atomic_store(&chunk.mesh_done, true)
}

chunk_get_cube :: proc(chunk: ^Chunk, x, y, z: int) -> Cube_Kind {
	results := make([dynamic]int, context.temp_allocator)

	if ii_tree_overlap(&chunk.columns[z][x], y, y + 1, &results) {
		if len(results) > 0 {
			return ii_tree_data(&chunk.columns[z][x], results[0])
		}
	}

	return .Air
}

world_get_cube :: proc(world_x, world_y, world_z: int) -> (Cube_Kind, bool) {
	chunk_x := world_x / CHUNK_WIDTH
	chunk_z := world_z / CHUNK_WIDTH
	local_x := world_x % CHUNK_WIDTH
	local_z := world_z % CHUNK_WIDTH

	if local_x < 0 {
		local_x += CHUNK_WIDTH
		chunk_x -= 1
	}
	if local_z < 0 {
		local_z += CHUNK_WIDTH
		chunk_z -= 1
	}

	chunk_pos := Chunk_Pos{chunk_x, chunk_z}
	if chunk, exists := engine.chunks[chunk_pos]; exists {
		if !sync.atomic_load(&chunk.terrain_done) {
			return .Air, false
		}
		return chunk_get_cube(chunk, local_x, world_y, local_z), true
	}

	return .Air, false
}

// regenerate_neighbor_chunk_meshes :: proc(new_chunk_pos: Chunk_Pos) {
// 	neighbors := [4]Chunk_Pos {
// 		{new_chunk_pos[0] - 1, new_chunk_pos[1]},
// 		{new_chunk_pos[0] + 1, new_chunk_pos[1]},
// 		{new_chunk_pos[0], new_chunk_pos[1] - 1},
// 		{new_chunk_pos[0], new_chunk_pos[1] + 1},
// 	}

// 	for neighbor_pos in neighbors {
// 		if chunk, exists := &engine.chunks[neighbor_pos]; exists {
// 			chunk_finalize(chunk)
// 		}
// 	}
// }

voxel_chunk_raycast_column :: proc(
	chunk: ^Chunk,
	x, z: int,
	y_start, y_end: int,
) -> (
	hits: [dynamic]int,
) {
	hits = make([dynamic]int)
	ii_tree_overlap(&chunk.columns[z][x], y_start, y_end, &hits)
	return
}

chunk_init_empty :: proc(chunk: ^Chunk, pos: Chunk_Pos) {
	chunk.pos = pos
	chunk.transform_buffer = engine.device->newBufferWithLength(size_of(Transformation_Data), {}) // TODO: ZII
	chunk.terrain_done = false
	chunk.mesh_done = false
}

// chunk_init_placeholder :: proc(chunk: ^Chunk, chunk_pos: Chunk_Pos) {
// 	chunk_init_empty(chunk, chunk_pos)
// 	for z in 0 ..< CHUNK_WIDTH do for x in 0 ..< CHUNK_WIDTH {
// 		height := 60 + (x + z) / 2

// 		chunk_set_vertical_run(chunk, x, z, 0, 50, .Stone)
// 		chunk_set_vertical_run(chunk, x, z, 50, height - 1, .Dirt)
// 		chunk_set_vertical_run(chunk, x, z, height - 1, height, .Grass)

// 		if (x + z) % 3 == 0 {
// 			chunk_set_vertical_run(chunk, x, z, height, height + 5, .Water)
// 		}
// 	}
// 	chunk_replace_mesh(chunk)
// }

chunk_get_max_height :: proc(chunk: ^Chunk) -> int {
	max_h := 0
	for z in 0 ..< CHUNK_WIDTH do for x in 0 ..< CHUNK_WIDTH {
		tree := &chunk.columns[z][x]
		for interval in tree.intervals {
			if interval.end > max_h {
				max_h = interval.end
			}
		}
	}
	return max_h
}

is_transparent :: proc(cube: Cube_Kind) -> bool {
	return cube == .Water
}

is_solid :: proc(cube: Cube_Kind) -> bool {
	if cube == .Air do return false
	if is_transparent(cube) do return false
	return true
}

should_emit_face :: proc(cube, neighbour: Cube_Kind, direction: Direction) -> bool {
	if is_transparent(cube) && cube == neighbour do return false
	if is_solid(neighbour) do return false
	if cube == .Water && direction != .Up do return false
	return true
}

chunk_generate_verices_and_indices :: proc(
	chunk: ^Chunk,
	allocator := context.allocator,
) -> (
	opaque_vertices: [dynamic]Vertex_Data,
	opaque_indices: [dynamic]u16,
	transparent_vertices: [dynamic]Vertex_Data,
	transparent_indices: [dynamic]u16,
) {
	opaque_vertices = make([dynamic]Vertex_Data, allocator)
	opaque_indices = make([dynamic]u16, allocator)
	transparent_vertices = make([dynamic]Vertex_Data, allocator)
	transparent_indices = make([dynamic]u16, allocator)

	max_height := chunk_get_max_height(chunk)

	append_face :: proc(
		target_vertices: ^[dynamic]Vertex_Data,
		target_indices: ^[dynamic]u16,
		v0, v1, v2, v3: Vertex_Data,
	) {
		base_idx := u16(len(target_vertices^))
		append(target_vertices, v0, v1, v2, v3)
		append(
			target_indices,
			base_idx + 0,
			base_idx + 1,
			base_idx + 2,
			base_idx + 2,
			base_idx + 3,
			base_idx + 0,
		)
	}

	for z in 0 ..< CHUNK_WIDTH do for x in 0 ..< CHUNK_WIDTH do for y in 0 ..= max_height {
		cube := chunk_get_cube(chunk, x, y, z)
		if cube == .Air do continue

		fx := f32(x)
		fy := f32(y)
		fz := f32(z)

		world_x := chunk.x * CHUNK_WIDTH + x
		world_y := y
		world_z := chunk.y * CHUNK_WIDTH + z

		neighbor_nx: Cube_Kind
		if x > 0 {
			neighbor_nx = chunk_get_cube(chunk, x - 1, y, z)
		} else {
			// neighbor_nx = world_get_cube(world_x - 1, world_y, world_z) or_else .Air
			neighbor_nx = .Air
		}

		neighbor_px: Cube_Kind
		if x < CHUNK_WIDTH - 1 {
			neighbor_px = chunk_get_cube(chunk, x + 1, y, z)
		} else {
			// neighbor_px = world_get_cube(world_x + 1, world_y, world_z) or_else .Air
			neighbor_px = .Air
		}

		neighbor_ny := chunk_get_cube(chunk, x, y - 1, z) if y > 0 else .Air
		neighbor_py := chunk_get_cube(chunk, x, y + 1, z) if y < max_height else .Air

		neighbor_nz: Cube_Kind
		if z > 0 {
			neighbor_nz = chunk_get_cube(chunk, x, y, z - 1)
		} else {
			// neighbor_nz = world_get_cube(world_x, world_y, world_z - 1) or_else .Air
			neighbor_nz = .Air
		}

		neighbor_pz: Cube_Kind
		if z < CHUNK_WIDTH - 1 {
			neighbor_pz = chunk_get_cube(chunk, x, y, z + 1)
		} else {
			// neighbor_pz = world_get_cube(world_x, world_y, world_z + 1) or_else .Air
			neighbor_pz = .Air
		}

		transparent := is_transparent(cube)
		target_vertices := &opaque_vertices
		target_indices := &opaque_indices
		if transparent {
			target_vertices = &transparent_vertices
			target_indices = &transparent_indices
		}

		calculate_vertex_ao :: proc(x, y, z: int, dx, dy, dz: int, chunk: ^Chunk, world_x, world_y, world_z: int) -> f32 {
			ao: f32 = 0.0

			check_cube :: proc(x, y, z: int, chunk: ^Chunk) -> bool {
				if x >= 0 && x < CHUNK_WIDTH && y >= 0 && z >= 0 && z < CHUNK_WIDTH {
					c := chunk_get_cube(chunk, x, y, z)
					return is_solid(c)
				}
				return false
			}

			side1_x := x + dx
			side1_y := y + dy
			side1_z := z

			side2_x := x + dx
			side2_y := y + dy
			side2_z := z + dz

			corner_x := x + dx
			corner_y := y + dy
			corner_z := z + dz

			side1_occluded := check_cube(side1_x, side1_y, side1_z, chunk)
			side2_occluded := check_cube(side2_x, side2_y, side2_z, chunk)
			corner_occluded := check_cube(corner_x, corner_y, corner_z, chunk)

			if side1_occluded && side2_occluded {
				ao = 1.0
			} else {
				ao = f32(int(side1_occluded) + int(side2_occluded) + int(corner_occluded)) * 0.33
			}

			return ao
		}

		emit_face_with_images :: proc(target_vertices: ^[dynamic]Vertex_Data, target_indices: ^[dynamic]u16, v0, v1, v2, v3: [4]f32, images: [MAX_IMAGES_PER_FACE]Image_Id, ao0, ao1, ao2, ao3: f32) {
			base_image_id := images[0]
			if base_image_id == nil do base_image_id = .Missing
			base_texture_layer := f32(base_image_id)

			overlay_image_id := images[1] if len(images) > 1 else nil
			overlay_texture_layer: f32 = 0.0
			if overlay_image_id != nil {
				overlay_texture_layer = f32(overlay_image_id)
			} else {
				overlay_texture_layer = -(ao0 + 1.0)
			}

			ao1_val := -(ao1 + 1.0) if overlay_image_id == nil else overlay_texture_layer
			ao2_val := -(ao2 + 1.0) if overlay_image_id == nil else overlay_texture_layer
			ao3_val := -(ao3 + 1.0) if overlay_image_id == nil else overlay_texture_layer

			append_face(target_vertices, target_indices, Vertex_Data{{v0[0], v0[1], v0[2], v0[3]}, {0.0, 0.0, base_texture_layer, overlay_texture_layer}}, Vertex_Data{{v1[0], v1[1], v1[2], v1[3]}, {1.0, 0.0, base_texture_layer, ao1_val}}, Vertex_Data{{v2[0], v2[1], v2[2], v2[3]}, {1.0, 1.0, base_texture_layer, ao2_val}}, Vertex_Data{{v3[0], v3[1], v3[2], v3[3]}, {0.0, 1.0, base_texture_layer, ao3_val}})
		}

		if should_emit_face(cube, neighbor_pz, .North) {
			ao0 := calculate_vertex_ao(x, y, z, -1, -1, 1, chunk, world_x, world_y, world_z)
			ao1 := calculate_vertex_ao(x, y, z, 1, -1, 1, chunk, world_x, world_y, world_z)
			ao2 := calculate_vertex_ao(x, y, z, 1, 1, 1, chunk, world_x, world_y, world_z)
			ao3 := calculate_vertex_ao(x, y, z, -1, 1, 1, chunk, world_x, world_y, world_z)
			emit_face_with_images(target_vertices, target_indices, {fx - 0.5, fy - 0.5, fz + 0.5, 1.0}, {fx + 0.5, fy - 0.5, fz + 0.5, 1.0}, {fx + 0.5, fy + 0.5, fz + 0.5, 1.0}, {fx - 0.5, fy + 0.5, fz + 0.5, 1.0}, cube_kind_sides_image_ids[cube][.North], ao0, ao1, ao2, ao3)
		}

		if should_emit_face(cube, neighbor_nz, .South) {
			ao0 := calculate_vertex_ao(x, y, z, 1, -1, -1, chunk, world_x, world_y, world_z)
			ao1 := calculate_vertex_ao(x, y, z, -1, -1, -1, chunk, world_x, world_y, world_z)
			ao2 := calculate_vertex_ao(x, y, z, -1, 1, -1, chunk, world_x, world_y, world_z)
			ao3 := calculate_vertex_ao(x, y, z, 1, 1, -1, chunk, world_x, world_y, world_z)
			emit_face_with_images(target_vertices, target_indices, {fx + 0.5, fy - 0.5, fz - 0.5, 1.0}, {fx - 0.5, fy - 0.5, fz - 0.5, 1.0}, {fx - 0.5, fy + 0.5, fz - 0.5, 1.0}, {fx + 0.5, fy + 0.5, fz - 0.5, 1.0}, cube_kind_sides_image_ids[cube][.South], ao0, ao1, ao2, ao3)
		}

		if should_emit_face(cube, neighbor_py, .Up) {
			ao0 := calculate_vertex_ao(x, y, z, -1, 1, 1, chunk, world_x, world_y, world_z)
			ao1 := calculate_vertex_ao(x, y, z, 1, 1, 1, chunk, world_x, world_y, world_z)
			ao2 := calculate_vertex_ao(x, y, z, 1, 1, -1, chunk, world_x, world_y, world_z)
			ao3 := calculate_vertex_ao(x, y, z, -1, 1, -1, chunk, world_x, world_y, world_z)
			emit_face_with_images(target_vertices, target_indices, {fx - 0.5, fy + 0.5, fz + 0.5, 1.0}, {fx + 0.5, fy + 0.5, fz + 0.5, 1.0}, {fx + 0.5, fy + 0.5, fz - 0.5, 1.0}, {fx - 0.5, fy + 0.5, fz - 0.5, 1.0}, cube_kind_sides_image_ids[cube][.Up], ao0, ao1, ao2, ao3)
			if cube == .Water {
				emit_face_with_images(target_vertices, target_indices, {fx - 0.5, fy + 0.5, fz - 0.5, 1.0}, {fx + 0.5, fy + 0.5, fz - 0.5, 1.0}, {fx + 0.5, fy + 0.5, fz + 0.5, 1.0}, {fx - 0.5, fy + 0.5, fz + 0.5, 1.0}, cube_kind_sides_image_ids[cube][.Up], ao3, ao2, ao1, ao0)
			}
		}

		if should_emit_face(cube, neighbor_ny, .Down) {
			ao0 := calculate_vertex_ao(x, y, z, -1, -1, -1, chunk, world_x, world_y, world_z)
			ao1 := calculate_vertex_ao(x, y, z, 1, -1, -1, chunk, world_x, world_y, world_z)
			ao2 := calculate_vertex_ao(x, y, z, 1, -1, 1, chunk, world_x, world_y, world_z)
			ao3 := calculate_vertex_ao(x, y, z, -1, -1, 1, chunk, world_x, world_y, world_z)
			emit_face_with_images(target_vertices, target_indices, {fx - 0.5, fy - 0.5, fz - 0.5, 1.0}, {fx + 0.5, fy - 0.5, fz - 0.5, 1.0}, {fx + 0.5, fy - 0.5, fz + 0.5, 1.0}, {fx - 0.5, fy - 0.5, fz + 0.5, 1.0}, cube_kind_sides_image_ids[cube][.Down], ao0, ao1, ao2, ao3)
		}

		if should_emit_face(cube, neighbor_nx, .West) {
			ao0 := calculate_vertex_ao(x, y, z, -1, -1, -1, chunk, world_x, world_y, world_z)
			ao1 := calculate_vertex_ao(x, y, z, -1, -1, 1, chunk, world_x, world_y, world_z)
			ao2 := calculate_vertex_ao(x, y, z, -1, 1, 1, chunk, world_x, world_y, world_z)
			ao3 := calculate_vertex_ao(x, y, z, -1, 1, -1, chunk, world_x, world_y, world_z)
			emit_face_with_images(target_vertices, target_indices, {fx - 0.5, fy - 0.5, fz - 0.5, 1.0}, {fx - 0.5, fy - 0.5, fz + 0.5, 1.0}, {fx - 0.5, fy + 0.5, fz + 0.5, 1.0}, {fx - 0.5, fy + 0.5, fz - 0.5, 1.0}, cube_kind_sides_image_ids[cube][.West], ao0, ao1, ao2, ao3)
		}

		if should_emit_face(cube, neighbor_px, .East) {
			ao0 := calculate_vertex_ao(x, y, z, 1, -1, 1, chunk, world_x, world_y, world_z)
			ao1 := calculate_vertex_ao(x, y, z, 1, -1, -1, chunk, world_x, world_y, world_z)
			ao2 := calculate_vertex_ao(x, y, z, 1, 1, -1, chunk, world_x, world_y, world_z)
			ao3 := calculate_vertex_ao(x, y, z, 1, 1, 1, chunk, world_x, world_y, world_z)
			emit_face_with_images(target_vertices, target_indices, {fx + 0.5, fy - 0.5, fz + 0.5, 1.0}, {fx + 0.5, fy - 0.5, fz - 0.5, 1.0}, {fx + 0.5, fy + 0.5, fz - 0.5, 1.0}, {fx + 0.5, fy + 0.5, fz + 0.5, 1.0}, cube_kind_sides_image_ids[cube][.East], ao0, ao1, ao2, ao3)
		}
	}

	return
}


render_chunk :: proc(
	transform_buffer: ^MTL.Buffer,
	encoder: ^MTL.RenderCommandEncoder,
	vertex_buffer: ^MTL.Buffer,
	index_buffer: ^MTL.Buffer,
	index_count: int,
) {
	assert(vertex_buffer != nil, "Vertex buffer is nil")
	assert(index_buffer != nil, "Index buffer is nil")
	assert(transform_buffer != nil, "Transform buffer is nil")
	assert(index_count > 0, "Index count is 0")

	encoder->setVertexBuffer(vertex_buffer, 0, 0)
	encoder->setVertexBuffer(transform_buffer, 0, 1)
	encoder->setFragmentTexture(engine.atlas_texture.tex, 0)
	encoder->setFragmentBuffer(engine.atlas_info_buffer, 0, 2)
	encoder->setFragmentBuffer(engine.time_buffer, 0, 3)
	encoder->setFragmentBuffer(engine.camera_pos_buffer, 0, 4)
	encoder->setFragmentBuffer(engine.fog_params_buffer, 0, 5)
	encoder->setFragmentBuffer(engine.is_underwater_buffer, 0, 6)
	encoder->drawIndexedPrimitives(.Triangle, NS.UInteger(index_count), .UInt16, index_buffer, 0)
}
