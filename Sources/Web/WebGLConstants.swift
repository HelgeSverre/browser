/// Complete WebGL 1.0 and WebGL 2.0 `GLenum` / constant tables per Khronos WebGL specifications.
enum WebGLConstants {
    // MARK: - ClearBufferMask
    static let depthBufferBit: UInt32 = 0x0000_0100
    static let stencilBufferBit: UInt32 = 0x0000_0400
    static let colorBufferBit: UInt32 = 0x0000_4000

    // MARK: - BeginMode
    static let points: UInt32 = 0x0000
    static let lines: UInt32 = 0x0001
    static let lineLoop: UInt32 = 0x0002
    static let lineStrip: UInt32 = 0x0003
    static let triangles: UInt32 = 0x0004
    static let triangleStrip: UInt32 = 0x0005
    static let triangleFan: UInt32 = 0x0006

    // MARK: - BlendingFactor
    static let zero: UInt32 = 0
    static let one: UInt32 = 1
    static let srcColor: UInt32 = 0x0300
    static let oneMinusSrcColor: UInt32 = 0x0301
    static let srcAlpha: UInt32 = 0x0302
    static let oneMinusSrcAlpha: UInt32 = 0x0303
    static let dstAlpha: UInt32 = 0x0304
    static let oneMinusDstAlpha: UInt32 = 0x0305
    static let dstColor: UInt32 = 0x0306
    static let oneMinusDstColor: UInt32 = 0x0307
    static let srcAlphaSaturate: UInt32 = 0x0308

    // MARK: - BlendEquation
    static let funcAdd: UInt32 = 0x8006
    static let blendEquation: UInt32 = 0x8009
    static let blendEquationRGB: UInt32 = 0x8009
    static let blendEquationAlpha: UInt32 = 0x883D
    static let funcSubtract: UInt32 = 0x800A
    static let funcReverseSubtract: UInt32 = 0x800B
    static let blendDstRGB: UInt32 = 0x80C8
    static let blendSrcRGB: UInt32 = 0x80C9
    static let blendDstAlpha: UInt32 = 0x80CA
    static let blendSrcAlpha: UInt32 = 0x80CB
    static let constantColor: UInt32 = 0x8001
    static let oneMinusConstantColor: UInt32 = 0x8002
    static let constantAlpha: UInt32 = 0x8003
    static let oneMinusConstantAlpha: UInt32 = 0x8004
    static let blendColor: UInt32 = 0x8005

    // MARK: - Buffer Objects
    static let arrayBuffer: UInt32 = 0x8892
    static let elementArrayBuffer: UInt32 = 0x8893
    static let arrayBufferBinding: UInt32 = 0x8894
    static let elementArrayBufferBinding: UInt32 = 0x8895
    static let streamDraw: UInt32 = 0x88E0
    static let staticDraw: UInt32 = 0x88E4
    static let dynamicDraw: UInt32 = 0x88E8
    static let bufferSize: UInt32 = 0x8764
    static let bufferUsage: UInt32 = 0x8765
    static let currentVertexAttrib: UInt32 = 0x8626

    // MARK: - CullFaceMode
    static let front: UInt32 = 0x0404
    static let back: UInt32 = 0x0405
    static let frontAndBack: UInt32 = 0x0408

    // MARK: - EnableCap
    static let cullFace: UInt32 = 0x0B44
    static let blend: UInt32 = 0x0BE2
    static let dither: UInt32 = 0x0BD0
    static let stencilTest: UInt32 = 0x0B90
    static let depthTest: UInt32 = 0x0B71
    static let scissorTest: UInt32 = 0x0C11
    static let polygonOffsetFill: UInt32 = 0x8037
    static let sampleAlphaToCoverage: UInt32 = 0x809E
    static let sampleCoverage: UInt32 = 0x80A0

    // MARK: - ErrorCode
    static let noError: UInt32 = 0
    static let invalidEnum: UInt32 = 0x0500
    static let invalidValue: UInt32 = 0x0501
    static let invalidOperation: UInt32 = 0x0502
    static let outOfMemory: UInt32 = 0x0505
    static let invalidFramebufferOperation: UInt32 = 0x0506
    static let contextLostWebGL: UInt32 = 0x9242

    // MARK: - FrontFaceDirection
    static let cw: UInt32 = 0x0900
    static let ccw: UInt32 = 0x0901

    // MARK: - GetPName
    static let lineWidth: UInt32 = 0x0B21
    static let aliasedPointSizeRange: UInt32 = 0x846D
    static let aliasedLineWidthRange: UInt32 = 0x846E
    static let cullFaceMode: UInt32 = 0x0B45
    static let frontFace: UInt32 = 0x0B46
    static let depthRange: UInt32 = 0x0B70
    static let depthWritemask: UInt32 = 0x0B72
    static let depthClearValue: UInt32 = 0x0B73
    static let depthFunc: UInt32 = 0x0B74
    static let stencilClearValue: UInt32 = 0x0B91
    static let stencilFunc: UInt32 = 0x0B92
    static let stencilFail: UInt32 = 0x0B94
    static let stencilPassDepthFail: UInt32 = 0x0B95
    static let stencilPassDepthPass: UInt32 = 0x0B96
    static let stencilRef: UInt32 = 0x0B97
    static let stencilValueMask: UInt32 = 0x0B93
    static let stencilWritemask: UInt32 = 0x0B98
    static let stencilBackFunc: UInt32 = 0x8800
    static let stencilBackFail: UInt32 = 0x8801
    static let stencilBackPassDepthFail: UInt32 = 0x8802
    static let stencilBackPassDepthPass: UInt32 = 0x8803
    static let stencilBackRef: UInt32 = 0x8CA3
    static let stencilBackValueMask: UInt32 = 0x8CA4
    static let stencilBackWritemask: UInt32 = 0x8CA5
    static let viewport: UInt32 = 0x0BA2
    static let scissorBox: UInt32 = 0x0C10
    static let colorClearValue: UInt32 = 0x0C22
    static let colorWritemask: UInt32 = 0x0C23
    static let unpackAlignment: UInt32 = 0x0CF5
    static let packAlignment: UInt32 = 0x0D05
    static let maxTextureSize: UInt32 = 0x0D33
    static let maxViewportDims: UInt32 = 0x0D3A
    static let subpixelBits: UInt32 = 0x0D50
    static let redBits: UInt32 = 0x0D52
    static let greenBits: UInt32 = 0x0D53
    static let blueBits: UInt32 = 0x0D54
    static let alphaBits: UInt32 = 0x0D55
    static let depthBits: UInt32 = 0x0D56
    static let stencilBits: UInt32 = 0x0D57
    static let polygonOffsetUnits: UInt32 = 0x2A00
    static let polygonOffsetFactor: UInt32 = 0x8038
    static let textureBinding2D: UInt32 = 0x8069
    static let sampleBuffers: UInt32 = 0x80A8
    static let samples: UInt32 = 0x80A9
    static let sampleCoverageValue: UInt32 = 0x80AA
    static let sampleCoverageInvert: UInt32 = 0x80AB
    static let compressedTextureFormats: UInt32 = 0x86A3

    // MARK: - Hint
    static let dontCare: UInt32 = 0x1100
    static let fastest: UInt32 = 0x1101
    static let nicest: UInt32 = 0x1102
    static let generateMipmapHint: UInt32 = 0x8192

    // MARK: - DataType
    static let byte: UInt32 = 0x1400
    static let unsignedByte: UInt32 = 0x1401
    static let short: UInt32 = 0x1402
    static let unsignedShort: UInt32 = 0x1403
    static let int: UInt32 = 0x1404
    static let unsignedInt: UInt32 = 0x1405
    static let float: UInt32 = 0x1406

    // MARK: - PixelFormat
    static let depthComponent: UInt32 = 0x1902
    static let alpha: UInt32 = 0x1906
    static let rgb: UInt32 = 0x1907
    static let rgba: UInt32 = 0x1908
    static let luminance: UInt32 = 0x1909
    static let luminanceAlpha: UInt32 = 0x190A

    // MARK: - PixelType
    static let unsignedShort4444: UInt32 = 0x8033
    static let unsignedShort5551: UInt32 = 0x8034
    static let unsignedShort565: UInt32 = 0x8363

    // MARK: - Shaders
    static let fragmentShader: UInt32 = 0x8B30
    static let vertexShader: UInt32 = 0x8B31
    static let maxVertexAttribs: UInt32 = 0x8869
    static let maxVertexUniformVectors: UInt32 = 0x8DFB
    static let maxVaryingVectors: UInt32 = 0x8DFC
    static let maxCombinedTextureImageUnits: UInt32 = 0x8B4D
    static let maxVertexTextureImageUnits: UInt32 = 0x8B4C
    static let maxTextureImageUnits: UInt32 = 0x8872
    static let maxFragmentUniformVectors: UInt32 = 0x8DFD
    static let shaderType: UInt32 = 0x8B4F
    static let deleteStatus: UInt32 = 0x8B80
    static let linkStatus: UInt32 = 0x8B82
    static let validateStatus: UInt32 = 0x8B83
    static let attachedShaders: UInt32 = 0x8B85
    static let activeUniforms: UInt32 = 0x8B86
    static let activeAttributes: UInt32 = 0x8B89
    static let shadingLanguageVersion: UInt32 = 0x8B8C
    static let currentProgram: UInt32 = 0x8B8D
    static let compileStatus: UInt32 = 0x8B81

    // MARK: - Stencil / Depth Functions & Ops
    static let never: UInt32 = 0x0200
    static let less: UInt32 = 0x0201
    static let equal: UInt32 = 0x0202
    static let lequal: UInt32 = 0x0203
    static let greater: UInt32 = 0x0204
    static let notequal: UInt32 = 0x0205
    static let gequal: UInt32 = 0x0206
    static let always: UInt32 = 0x0207
    static let keep: UInt32 = 0x1E00
    static let replace: UInt32 = 0x1E01
    static let incr: UInt32 = 0x1E02
    static let decr: UInt32 = 0x1E03
    static let invert: UInt32 = 0x150A
    static let incrWrap: UInt32 = 0x8507
    static let decrWrap: UInt32 = 0x8508

    // MARK: - StringName
    static let vendor: UInt32 = 0x1F00
    static let renderer: UInt32 = 0x1F01
    static let version: UInt32 = 0x1F02

    // MARK: - Textures
    static let nearest: UInt32 = 0x2600
    static let linear: UInt32 = 0x2601
    static let nearestMipmapNearest: UInt32 = 0x2700
    static let linearMipmapNearest: UInt32 = 0x2701
    static let nearestMipmapLinear: UInt32 = 0x2702
    static let linearMipmapLinear: UInt32 = 0x2703
    static let textureMagFilter: UInt32 = 0x2800
    static let textureMinFilter: UInt32 = 0x2801
    static let textureWrapS: UInt32 = 0x2802
    static let textureWrapT: UInt32 = 0x2803
    static let texture2D: UInt32 = 0x0DE1
    static let texture: UInt32 = 0x1702
    static let textureCubeMap: UInt32 = 0x8513
    static let textureBindingCubeMap: UInt32 = 0x8514
    static let textureCubeMapPositiveX: UInt32 = 0x8515
    static let textureCubeMapNegativeX: UInt32 = 0x8516
    static let textureCubeMapPositiveY: UInt32 = 0x8517
    static let textureCubeMapNegativeY: UInt32 = 0x8518
    static let textureCubeMapPositiveZ: UInt32 = 0x8519
    static let textureCubeMapNegativeZ: UInt32 = 0x851A
    static let maxCubeMapTextureSize: UInt32 = 0x851C
    static let texture0: UInt32 = 0x84C0
    static let activeTexture: UInt32 = 0x84E0
    static let repeatMode: UInt32 = 0x2901
    static let clampToEdge: UInt32 = 0x812F
    static let mirroredRepeat: UInt32 = 0x8370

    // MARK: - Uniform Types
    static let floatVec2: UInt32 = 0x8B50
    static let floatVec3: UInt32 = 0x8B51
    static let floatVec4: UInt32 = 0x8B52
    static let intVec2: UInt32 = 0x8B53
    static let intVec3: UInt32 = 0x8B54
    static let intVec4: UInt32 = 0x8B55
    static let bool: UInt32 = 0x8B56
    static let boolVec2: UInt32 = 0x8B57
    static let boolVec3: UInt32 = 0x8B58
    static let boolVec4: UInt32 = 0x8B59
    static let floatMat2: UInt32 = 0x8B5A
    static let floatMat3: UInt32 = 0x8B5B
    static let floatMat4: UInt32 = 0x8B5C
    static let sampler2D: UInt32 = 0x8B5E
    static let samplerCube: UInt32 = 0x8B60

    // MARK: - Vertex Arrays
    static let vertexAttribArrayEnabled: UInt32 = 0x8622
    static let vertexAttribArraySize: UInt32 = 0x8623
    static let vertexAttribArrayStride: UInt32 = 0x8624
    static let vertexAttribArrayType: UInt32 = 0x8625
    static let vertexAttribArrayNormalized: UInt32 = 0x886A
    static let vertexAttribArrayPointer: UInt32 = 0x8645
    static let vertexAttribArrayBufferBinding: UInt32 = 0x889F

    // MARK: - Read Format
    static let implementationColorReadType: UInt32 = 0x8B9A
    static let implementationColorReadFormat: UInt32 = 0x8B9B

    // MARK: - Shader Precision
    static let lowFloat: UInt32 = 0x8DF0
    static let mediumFloat: UInt32 = 0x8DF1
    static let highFloat: UInt32 = 0x8DF2
    static let lowInt: UInt32 = 0x8DF3
    static let mediumInt: UInt32 = 0x8DF4
    static let highInt: UInt32 = 0x8DF5

    // MARK: - Framebuffer & Renderbuffer
    static let framebuffer: UInt32 = 0x8D40
    static let renderbuffer: UInt32 = 0x8D41
    static let rgba4: UInt32 = 0x8056
    static let rgb5A1: UInt32 = 0x8057
    static let rgb565: UInt32 = 0x8D62
    static let depthComponent16: UInt32 = 0x81A5
    static let stencilIndex8: UInt32 = 0x8D48
    static let depthStencil: UInt32 = 0x84F9
    static let renderbufferWidth: UInt32 = 0x8D42
    static let renderbufferHeight: UInt32 = 0x8D43
    static let renderbufferInternalFormat: UInt32 = 0x8D44
    static let renderbufferRedSize: UInt32 = 0x8D50
    static let renderbufferGreenSize: UInt32 = 0x8D51
    static let renderbufferBlueSize: UInt32 = 0x8D52
    static let renderbufferAlphaSize: UInt32 = 0x8D53
    static let renderbufferDepthSize: UInt32 = 0x8D54
    static let renderbufferStencilSize: UInt32 = 0x8D55
    static let framebufferAttachmentObjectType: UInt32 = 0x8CD0
    static let framebufferAttachmentObjectName: UInt32 = 0x8CD1
    static let framebufferAttachmentTextureLevel: UInt32 = 0x8CD2
    static let framebufferAttachmentTextureCubeMapFace: UInt32 = 0x8CD3
    static let colorAttachment0: UInt32 = 0x8CE0
    static let depthAttachment: UInt32 = 0x8D00
    static let stencilAttachment: UInt32 = 0x8D20
    static let depthStencilAttachment: UInt32 = 0x821A
    static let none: UInt32 = 0
    static let framebufferComplete: UInt32 = 0x8CD5
    static let framebufferIncompleteAttachment: UInt32 = 0x8CD6
    static let framebufferIncompleteMissingAttachment: UInt32 = 0x8CD7
    static let framebufferIncompleteDimensions: UInt32 = 0x8CD9
    static let framebufferUnsupported: UInt32 = 0x8CDD
    static let framebufferBinding: UInt32 = 0x8CA6
    static let renderbufferBinding: UInt32 = 0x8CA7
    static let maxRenderbufferSize: UInt32 = 0x84E8

    // MARK: - WebGL-specific
    static let unpackFlipYWebGL: UInt32 = 0x9240
    static let unpackPremultiplyAlphaWebGL: UInt32 = 0x9241
    static let unpackColorspaceConversionWebGL: UInt32 = 0x9243
    static let browserDefaultWebGL: UInt32 = 0x9244

    // MARK: - WebGL 2 Constants
    static let readBuffer: UInt32 = 0x0C02
    static let unpackRowLength: UInt32 = 0x0CF2
    static let unpackSkipRows: UInt32 = 0x0CF3
    static let unpackSkipPixels: UInt32 = 0x0CF4
    static let packRowLength: UInt32 = 0x0D02
    static let packSkipRows: UInt32 = 0x0D03
    static let packSkipPixels: UInt32 = 0x0D04
    static let color: UInt32 = 0x1800
    static let depth: UInt32 = 0x1801
    static let stencil: UInt32 = 0x1802
    static let red: UInt32 = 0x1903
    static let rgb8: UInt32 = 0x8051
    static let rgba8: UInt32 = 0x8058
    static let rgb10A2: UInt32 = 0x8059
    static let textureBinding3D: UInt32 = 0x806A
    static let unpackSkipImages: UInt32 = 0x806D
    static let unpackImageHeight: UInt32 = 0x806E
    static let texture3D: UInt32 = 0x806F
    static let textureWrapR: UInt32 = 0x8072
    static let max3DTextureSize: UInt32 = 0x8073
    static let unsignedInt2101010Rev: UInt32 = 0x8368
    static let maxElementsVertices: UInt32 = 0x80E8
    static let maxElementsIndices: UInt32 = 0x80E9
    static let textureMinLod: UInt32 = 0x813A
    static let textureMaxLod: UInt32 = 0x813B
    static let textureBaseLevel: UInt32 = 0x813C
    static let textureMaxLevel: UInt32 = 0x813D
    static let min: UInt32 = 0x8007
    static let max: UInt32 = 0x8008
    static let depthComponent24: UInt32 = 0x81A6
    static let maxTextureLodBias: UInt32 = 0x84FD
    static let textureCompareMode: UInt32 = 0x884C
    static let textureCompareFunc: UInt32 = 0x884D
    static let currentQuery: UInt32 = 0x8865
    static let queryResult: UInt32 = 0x8866
    static let queryResultAvailable: UInt32 = 0x8867
    static let streamRead: UInt32 = 0x88E1
    static let streamCopy: UInt32 = 0x88E2
    static let staticRead: UInt32 = 0x88E5
    static let staticCopy: UInt32 = 0x88E6
    static let dynamicRead: UInt32 = 0x88E9
    static let dynamicCopy: UInt32 = 0x88EA
    static let maxDrawBuffers: UInt32 = 0x8824
    static let drawBuffer0: UInt32 = 0x8825
    static let maxFragmentUniformComponents: UInt32 = 0x8B49
    static let maxVertexUniformComponents: UInt32 = 0x8B4A
    static let sampler3D: UInt32 = 0x8B5F
    static let sampler2DShadow: UInt32 = 0x8B62
    static let fragmentShaderDerivativeHint: UInt32 = 0x8B8B
    static let pixelPackBuffer: UInt32 = 0x88EB
    static let pixelUnpackBuffer: UInt32 = 0x88EC
    static let pixelPackBufferBinding: UInt32 = 0x88ED
    static let pixelUnpackBufferBinding: UInt32 = 0x88EF
    static let floatMat2x3: UInt32 = 0x8B65
    static let floatMat2x4: UInt32 = 0x8B66
    static let floatMat3x2: UInt32 = 0x8B67
    static let floatMat3x4: UInt32 = 0x8B68
    static let floatMat4x2: UInt32 = 0x8B69
    static let floatMat4x3: UInt32 = 0x8B6A
    static let srgb: UInt32 = 0x8C40
    static let srgb8: UInt32 = 0x8C41
    static let srgb8Alpha8: UInt32 = 0x8C43
    static let compareRefToTexture: UInt32 = 0x884E
    static let rgba32f: UInt32 = 0x8814
    static let rgb32f: UInt32 = 0x8815
    static let rgba16f: UInt32 = 0x881A
    static let rgb16f: UInt32 = 0x881B
    static let vertexAttribArrayInteger: UInt32 = 0x88FD
    static let maxArrayTextureLayers: UInt32 = 0x88FF
    static let minProgramTexelOffset: UInt32 = 0x8904
    static let maxProgramTexelOffset: UInt32 = 0x8905
    static let maxVaryingComponents: UInt32 = 0x8B4B
    static let texture2DArray: UInt32 = 0x8C1A
    static let textureBinding2DArray: UInt32 = 0x8C1D
    static let r11fG11fB10f: UInt32 = 0x8C3A
    static let unsignedInt10f11f11fRev: UInt32 = 0x8C3B
    static let rgb9E5: UInt32 = 0x8C3D
    static let unsignedInt5999Rev: UInt32 = 0x8C3E
    static let transformFeedbackBufferMode: UInt32 = 0x8C7F
    static let maxTransformFeedbackSeparateComponents: UInt32 = 0x8C80
    static let transformFeedbackVaryings: UInt32 = 0x8C83
    static let transformFeedbackBufferStart: UInt32 = 0x8C84
    static let transformFeedbackBufferSize: UInt32 = 0x8C85
    static let transformFeedbackPrimitivesWritten: UInt32 = 0x8C88
    static let rasterizerDiscard: UInt32 = 0x8C89
    static let maxTransformFeedbackInterleavedComponents: UInt32 = 0x8C8A
    static let maxTransformFeedbackSeparateAttribs: UInt32 = 0x8C8B
    static let interleavedAttribs: UInt32 = 0x8C8C
    static let separateAttribs: UInt32 = 0x8C8D
    static let transformFeedbackBuffer: UInt32 = 0x8C8E
    static let transformFeedbackBufferBinding: UInt32 = 0x8C8F
    static let rgba32ui: UInt32 = 0x8D70
    static let rgb32ui: UInt32 = 0x8D71
    static let rgba16ui: UInt32 = 0x8D76
    static let rgb16ui: UInt32 = 0x8D77
    static let rgba8ui: UInt32 = 0x8D7C
    static let rgb8ui: UInt32 = 0x8D7D
    static let rgba32i: UInt32 = 0x8D82
    static let rgb32i: UInt32 = 0x8D83
    static let rgba16i: UInt32 = 0x8D88
    static let rgb16i: UInt32 = 0x8D89
    static let rgba8i: UInt32 = 0x8D8E
    static let rgb8i: UInt32 = 0x8D8F
    static let redInteger: UInt32 = 0x8D94
    static let rgbInteger: UInt32 = 0x8D98
    static let rgbaInteger: UInt32 = 0x8D99
    static let sampler2DArray: UInt32 = 0x8DC1
    static let sampler2DArrayShadow: UInt32 = 0x8DC4
    static let samplerCubeShadow: UInt32 = 0x8DC5
    static let unsignedIntVec2: UInt32 = 0x8DC6
    static let unsignedIntVec3: UInt32 = 0x8DC7
    static let unsignedIntVec4: UInt32 = 0x8DC8
    static let intSampler2D: UInt32 = 0x8DCA
    static let intSampler3D: UInt32 = 0x8DCB
    static let intSamplerCube: UInt32 = 0x8DCC
    static let intSampler2DArray: UInt32 = 0x8DCF
    static let unsignedIntSampler2D: UInt32 = 0x8DD2
    static let unsignedIntSampler3D: UInt32 = 0x8DD3
    static let unsignedIntSamplerCube: UInt32 = 0x8DD4
    static let unsignedIntSampler2DArray: UInt32 = 0x8DD7
    static let depthComponent32f: UInt32 = 0x8CAC
    static let depth32fStencil8: UInt32 = 0x8CAD
    static let float32UnsignedInt248Rev: UInt32 = 0x8DAD
    static let framebufferAttachmentColorEncoding: UInt32 = 0x8210
    static let framebufferAttachmentComponentType: UInt32 = 0x8211
    static let framebufferAttachmentRedSize: UInt32 = 0x8212
    static let framebufferAttachmentGreenSize: UInt32 = 0x8213
    static let framebufferAttachmentBlueSize: UInt32 = 0x8214
    static let framebufferAttachmentAlphaSize: UInt32 = 0x8215
    static let framebufferAttachmentDepthSize: UInt32 = 0x8216
    static let framebufferAttachmentStencilSize: UInt32 = 0x8217
    static let framebufferDefault: UInt32 = 0x8218
    static let unsignedNormalized: UInt32 = 0x8C17
    static let drawFramebufferBinding: UInt32 = 0x8CA6
    static let readFramebuffer: UInt32 = 0x8CA8
    static let drawFramebuffer: UInt32 = 0x8CA9
    static let readFramebufferBinding: UInt32 = 0x8CAA
    static let renderbufferSamples: UInt32 = 0x8CAB
    static let framebufferAttachmentTextureLayer: UInt32 = 0x8CD4
    static let maxColorAttachments: UInt32 = 0x8CDF
    static let framebufferIncompleteMultisample: UInt32 = 0x8D56
    static let maxSamples: UInt32 = 0x8D57
    static let halfFloat: UInt32 = 0x140B
    static let rg: UInt32 = 0x8227
    static let rgInteger: UInt32 = 0x8228
    static let r8: UInt32 = 0x8229
    static let rg8: UInt32 = 0x822B
    static let r16f: UInt32 = 0x822D
    static let r32f: UInt32 = 0x822E
    static let rg16f: UInt32 = 0x822F
    static let rg32f: UInt32 = 0x8230
    static let r8i: UInt32 = 0x8231
    static let r8ui: UInt32 = 0x8232
    static let r16i: UInt32 = 0x8233
    static let r16ui: UInt32 = 0x8234
    static let r32i: UInt32 = 0x8235
    static let r32ui: UInt32 = 0x8236
    static let rg8i: UInt32 = 0x8237
    static let rg8ui: UInt32 = 0x8238
    static let rg16i: UInt32 = 0x8239
    static let rg16ui: UInt32 = 0x823A
    static let rg32i: UInt32 = 0x823B
    static let rg32ui: UInt32 = 0x823C
    static let vertexArrayBinding: UInt32 = 0x85B5
    static let r8Snorm: UInt32 = 0x8F94
    static let rg8Snorm: UInt32 = 0x8F95
    static let rgb8Snorm: UInt32 = 0x8F96
    static let rgba8Snorm: UInt32 = 0x8F97
    static let signedNormalized: UInt32 = 0x8F9C
    static let copyReadBuffer: UInt32 = 0x8F36
    static let copyWriteBuffer: UInt32 = 0x8F37
    static let copyReadBufferBinding: UInt32 = 0x8F36
    static let copyWriteBufferBinding: UInt32 = 0x8F37
    static let uniformBuffer: UInt32 = 0x8A11
    static let uniformBufferBinding: UInt32 = 0x8A28
    static let uniformBufferStart: UInt32 = 0x8A29
    static let uniformBufferSize: UInt32 = 0x8A2A
    static let maxVertexUniformBlocks: UInt32 = 0x8A2B
    static let maxFragmentUniformBlocks: UInt32 = 0x8A2D
    static let maxCombinedUniformBlocks: UInt32 = 0x8A2E
    static let maxUniformBufferBindings: UInt32 = 0x8A2F
    static let maxUniformBlockSize: UInt32 = 0x8A30
    static let maxCombinedVertexUniformComponents: UInt32 = 0x8A31
    static let maxCombinedFragmentUniformComponents: UInt32 = 0x8A33
    static let uniformBufferOffsetAlignment: UInt32 = 0x8A34
    static let activeUniformBlocks: UInt32 = 0x8A36
    static let uniformType: UInt32 = 0x8A37
    static let uniformSize: UInt32 = 0x8A38
    static let uniformBlockIndex: UInt32 = 0x8A3A
    static let uniformOffset: UInt32 = 0x8A3B
    static let uniformArrayStride: UInt32 = 0x8A3C
    static let uniformMatrixStride: UInt32 = 0x8A3D
    static let uniformIsRowMajor: UInt32 = 0x8A3E
    static let uniformBlockBinding: UInt32 = 0x8A3F
    static let uniformBlockDataSize: UInt32 = 0x8A40
    static let uniformBlockActiveUniforms: UInt32 = 0x8A42
    static let uniformBlockActiveUniformIndices: UInt32 = 0x8A43
    static let uniformBlockReferencedByVertexShader: UInt32 = 0x8A44
    static let uniformBlockReferencedByFragmentShader: UInt32 = 0x8A46
    static let invalidIndex: UInt32 = 0xFFFF_FFFF
    static let maxVertexOutputComponents: UInt32 = 0x9122
    static let maxFragmentInputComponents: UInt32 = 0x9125
    static let maxServerWaitTimeout: UInt32 = 0x9111
    static let objectType: UInt32 = 0x9112
    static let syncCondition: UInt32 = 0x9113
    static let syncStatus: UInt32 = 0x9114
    static let syncFlags: UInt32 = 0x9115
    static let syncFence: UInt32 = 0x9116
    static let syncGpuCommandsComplete: UInt32 = 0x9117
    static let unsignaled: UInt32 = 0x9118
    static let signaled: UInt32 = 0x9119
    static let alreadySignaled: UInt32 = 0x911A
    static let timeoutExpired: UInt32 = 0x911B
    static let conditionSatisfied: UInt32 = 0x911C
    static let waitFailed: UInt32 = 0x911D
    static let syncFlushCommandsBit: UInt32 = 0x0000_0001
    static let vertexAttribArrayDivisor: UInt32 = 0x88FE
    static let anySamplesPassed: UInt32 = 0x8C2F
    static let anySamplesPassedConservative: UInt32 = 0x8D6A
    static let samplerBinding: UInt32 = 0x8919
    static let rgb10A2ui: UInt32 = 0x906F
    static let int2101010Rev: UInt32 = 0x8D9F
    static let transformFeedback: UInt32 = 0x8E22
    static let transformFeedbackPaused: UInt32 = 0x8E23
    static let transformFeedbackActive: UInt32 = 0x8E24
    static let transformFeedbackBinding: UInt32 = 0x8E25
    static let textureImmutableFormat: UInt32 = 0x912F
    static let maxElementIndex: UInt32 = 0x8D6B
    static let textureImmutableLevels: UInt32 = 0x82DF
    static let unsignedInt248: UInt32 = 0x84FA
    static let depth24Stencil8: UInt32 = 0x88F0

    // MARK: - Extension Constants
    static let halfFloatOES: UInt32 = 0x8D61
    static let textureMaxAnisotropyEXT: UInt32 = 0x84FE
    static let maxTextureMaxAnisotropyEXT: UInt32 = 0x84FF
    static let completionStatusKHR: UInt32 = 0x91B1
    static let unmaskedVendorWebGL: UInt32 = 0x9245
    static let unmaskedRendererWebGL: UInt32 = 0x9246
    static let maxClientWaitTimeoutWebGL: UInt32 = 0x9247

    /// All WebGL 1.0 constants installed on `WebGLRenderingContext` and `WebGL2RenderingContext`.
    static let webgl1: [(String, Double)] = {
        var entries: [(String, UInt32)] = [
            // ClearBufferMask
            ("DEPTH_BUFFER_BIT", depthBufferBit),
            ("STENCIL_BUFFER_BIT", stencilBufferBit),
            ("COLOR_BUFFER_BIT", colorBufferBit),
            // BeginMode
            ("POINTS", points),
            ("LINES", lines),
            ("LINE_LOOP", lineLoop),
            ("LINE_STRIP", lineStrip),
            ("TRIANGLES", triangles),
            ("TRIANGLE_STRIP", triangleStrip),
            ("TRIANGLE_FAN", triangleFan),
            // BlendingFactorDest / Src
            ("ZERO", zero),
            ("ONE", one),
            ("SRC_COLOR", srcColor),
            ("ONE_MINUS_SRC_COLOR", oneMinusSrcColor),
            ("SRC_ALPHA", srcAlpha),
            ("ONE_MINUS_SRC_ALPHA", oneMinusSrcAlpha),
            ("DST_ALPHA", dstAlpha),
            ("ONE_MINUS_DST_ALPHA", oneMinusDstAlpha),
            ("DST_COLOR", dstColor),
            ("ONE_MINUS_DST_COLOR", oneMinusDstColor),
            ("SRC_ALPHA_SATURATE", srcAlphaSaturate),
            // BlendEquationSeparate
            ("FUNC_ADD", funcAdd),
            ("BLEND_EQUATION", blendEquation),
            ("BLEND_EQUATION_RGB", blendEquationRGB),
            ("BLEND_EQUATION_ALPHA", blendEquationAlpha),
            // BlendSubtract
            ("FUNC_SUBTRACT", funcSubtract),
            ("FUNC_REVERSE_SUBTRACT", funcReverseSubtract),
            // Separate Blend Functions
            ("BLEND_DST_RGB", blendDstRGB),
            ("BLEND_SRC_RGB", blendSrcRGB),
            ("BLEND_DST_ALPHA", blendDstAlpha),
            ("BLEND_SRC_ALPHA", blendSrcAlpha),
            ("CONSTANT_COLOR", constantColor),
            ("ONE_MINUS_CONSTANT_COLOR", oneMinusConstantColor),
            ("CONSTANT_ALPHA", constantAlpha),
            ("ONE_MINUS_CONSTANT_ALPHA", oneMinusConstantAlpha),
            ("BLEND_COLOR", blendColor),
            // Buffer Objects
            ("ARRAY_BUFFER", arrayBuffer),
            ("ELEMENT_ARRAY_BUFFER", elementArrayBuffer),
            ("ARRAY_BUFFER_BINDING", arrayBufferBinding),
            ("ELEMENT_ARRAY_BUFFER_BINDING", elementArrayBufferBinding),
            ("STREAM_DRAW", streamDraw),
            ("STATIC_DRAW", staticDraw),
            ("DYNAMIC_DRAW", dynamicDraw),
            ("BUFFER_SIZE", bufferSize),
            ("BUFFER_USAGE", bufferUsage),
            ("CURRENT_VERTEX_ATTRIB", currentVertexAttrib),
            // CullFaceMode
            ("FRONT", front),
            ("BACK", back),
            ("FRONT_AND_BACK", frontAndBack),
            // EnableCap
            ("CULL_FACE", cullFace),
            ("BLEND", blend),
            ("DITHER", dither),
            ("STENCIL_TEST", stencilTest),
            ("DEPTH_TEST", depthTest),
            ("SCISSOR_TEST", scissorTest),
            ("POLYGON_OFFSET_FILL", polygonOffsetFill),
            ("SAMPLE_ALPHA_TO_COVERAGE", sampleAlphaToCoverage),
            ("SAMPLE_COVERAGE", sampleCoverage),
            // ErrorCode
            ("NO_ERROR", noError),
            ("INVALID_ENUM", invalidEnum),
            ("INVALID_VALUE", invalidValue),
            ("INVALID_OPERATION", invalidOperation),
            ("OUT_OF_MEMORY", outOfMemory),
            // FrontFaceDirection
            ("CW", cw),
            ("CCW", ccw),
            // GetPName
            ("LINE_WIDTH", lineWidth),
            ("ALIASED_POINT_SIZE_RANGE", aliasedPointSizeRange),
            ("ALIASED_LINE_WIDTH_RANGE", aliasedLineWidthRange),
            ("CULL_FACE_MODE", cullFaceMode),
            ("FRONT_FACE", frontFace),
            ("DEPTH_RANGE", depthRange),
            ("DEPTH_WRITEMASK", depthWritemask),
            ("DEPTH_CLEAR_VALUE", depthClearValue),
            ("DEPTH_FUNC", depthFunc),
            ("STENCIL_CLEAR_VALUE", stencilClearValue),
            ("STENCIL_FUNC", stencilFunc),
            ("STENCIL_FAIL", stencilFail),
            ("STENCIL_PASS_DEPTH_FAIL", stencilPassDepthFail),
            ("STENCIL_PASS_DEPTH_PASS", stencilPassDepthPass),
            ("STENCIL_REF", stencilRef),
            ("STENCIL_VALUE_MASK", stencilValueMask),
            ("STENCIL_WRITEMASK", stencilWritemask),
            ("STENCIL_BACK_FUNC", stencilBackFunc),
            ("STENCIL_BACK_FAIL", stencilBackFail),
            ("STENCIL_BACK_PASS_DEPTH_FAIL", stencilBackPassDepthFail),
            ("STENCIL_BACK_PASS_DEPTH_PASS", stencilBackPassDepthPass),
            ("STENCIL_BACK_REF", stencilBackRef),
            ("STENCIL_BACK_VALUE_MASK", stencilBackValueMask),
            ("STENCIL_BACK_WRITEMASK", stencilBackWritemask),
            ("VIEWPORT", viewport),
            ("SCISSOR_BOX", scissorBox),
            ("COLOR_CLEAR_VALUE", colorClearValue),
            ("COLOR_WRITEMASK", colorWritemask),
            ("UNPACK_ALIGNMENT", unpackAlignment),
            ("PACK_ALIGNMENT", packAlignment),
            ("MAX_TEXTURE_SIZE", maxTextureSize),
            ("MAX_VIEWPORT_DIMS", maxViewportDims),
            ("SUBPIXEL_BITS", subpixelBits),
            ("RED_BITS", redBits),
            ("GREEN_BITS", greenBits),
            ("BLUE_BITS", blueBits),
            ("ALPHA_BITS", alphaBits),
            ("DEPTH_BITS", depthBits),
            ("STENCIL_BITS", stencilBits),
            ("POLYGON_OFFSET_UNITS", polygonOffsetUnits),
            ("POLYGON_OFFSET_FACTOR", polygonOffsetFactor),
            ("TEXTURE_BINDING_2D", textureBinding2D),
            ("SAMPLE_BUFFERS", sampleBuffers),
            ("SAMPLES", samples),
            ("SAMPLE_COVERAGE_VALUE", sampleCoverageValue),
            ("SAMPLE_COVERAGE_INVERT", sampleCoverageInvert),
            ("COMPRESSED_TEXTURE_FORMATS", compressedTextureFormats),
            // HintMode / HintTarget
            ("DONT_CARE", dontCare),
            ("FASTEST", fastest),
            ("NICEST", nicest),
            ("GENERATE_MIPMAP_HINT", generateMipmapHint),
            // DataType
            ("BYTE", byte),
            ("UNSIGNED_BYTE", unsignedByte),
            ("SHORT", short),
            ("UNSIGNED_SHORT", unsignedShort),
            ("INT", int),
            ("UNSIGNED_INT", unsignedInt),
            ("FLOAT", float),
            // PixelFormat
            ("DEPTH_COMPONENT", depthComponent),
            ("ALPHA", alpha),
            ("RGB", rgb),
            ("RGBA", rgba),
            ("LUMINANCE", luminance),
            ("LUMINANCE_ALPHA", luminanceAlpha),
            // PixelType
            ("UNSIGNED_SHORT_4_4_4_4", unsignedShort4444),
            ("UNSIGNED_SHORT_5_5_5_1", unsignedShort5551),
            ("UNSIGNED_SHORT_5_6_5", unsignedShort565),
            // Shaders
            ("FRAGMENT_SHADER", fragmentShader),
            ("VERTEX_SHADER", vertexShader),
            ("MAX_VERTEX_ATTRIBS", maxVertexAttribs),
            ("MAX_VERTEX_UNIFORM_VECTORS", maxVertexUniformVectors),
            ("MAX_VARYING_VECTORS", maxVaryingVectors),
            ("MAX_COMBINED_TEXTURE_IMAGE_UNITS", maxCombinedTextureImageUnits),
            ("MAX_VERTEX_TEXTURE_IMAGE_UNITS", maxVertexTextureImageUnits),
            ("MAX_TEXTURE_IMAGE_UNITS", maxTextureImageUnits),
            ("MAX_FRAGMENT_UNIFORM_VECTORS", maxFragmentUniformVectors),
            ("SHADER_TYPE", shaderType),
            ("DELETE_STATUS", deleteStatus),
            ("LINK_STATUS", linkStatus),
            ("VALIDATE_STATUS", validateStatus),
            ("ATTACHED_SHADERS", attachedShaders),
            ("ACTIVE_UNIFORMS", activeUniforms),
            ("ACTIVE_ATTRIBUTES", activeAttributes),
            ("SHADING_LANGUAGE_VERSION", shadingLanguageVersion),
            ("CURRENT_PROGRAM", currentProgram),
            // StencilFunction
            ("NEVER", never),
            ("LESS", less),
            ("EQUAL", equal),
            ("LEQUAL", lequal),
            ("GREATER", greater),
            ("NOTEQUAL", notequal),
            ("GEQUAL", gequal),
            ("ALWAYS", always),
            // StencilOp
            ("KEEP", keep),
            ("REPLACE", replace),
            ("INCR", incr),
            ("DECR", decr),
            ("INVERT", invert),
            ("INCR_WRAP", incrWrap),
            ("DECR_WRAP", decrWrap),
            // StringName
            ("VENDOR", vendor),
            ("RENDERER", renderer),
            ("VERSION", version),
            // TextureMagFilter / TextureMinFilter / TextureParameterName
            ("NEAREST", nearest),
            ("LINEAR", linear),
            ("NEAREST_MIPMAP_NEAREST", nearestMipmapNearest),
            ("LINEAR_MIPMAP_NEAREST", linearMipmapNearest),
            ("NEAREST_MIPMAP_LINEAR", nearestMipmapLinear),
            ("LINEAR_MIPMAP_LINEAR", linearMipmapLinear),
            ("TEXTURE_MAG_FILTER", textureMagFilter),
            ("TEXTURE_MIN_FILTER", textureMinFilter),
            ("TEXTURE_WRAP_S", textureWrapS),
            ("TEXTURE_WRAP_T", textureWrapT),
            // TextureTarget
            ("TEXTURE_2D", texture2D),
            ("TEXTURE", texture),
            ("TEXTURE_CUBE_MAP", textureCubeMap),
            ("TEXTURE_BINDING_CUBE_MAP", textureBindingCubeMap),
            ("TEXTURE_CUBE_MAP_POSITIVE_X", textureCubeMapPositiveX),
            ("TEXTURE_CUBE_MAP_NEGATIVE_X", textureCubeMapNegativeX),
            ("TEXTURE_CUBE_MAP_POSITIVE_Y", textureCubeMapPositiveY),
            ("TEXTURE_CUBE_MAP_NEGATIVE_Y", textureCubeMapNegativeY),
            ("TEXTURE_CUBE_MAP_POSITIVE_Z", textureCubeMapPositiveZ),
            ("TEXTURE_CUBE_MAP_NEGATIVE_Z", textureCubeMapNegativeZ),
            ("MAX_CUBE_MAP_TEXTURE_SIZE", maxCubeMapTextureSize),
            // TextureUnit
            ("ACTIVE_TEXTURE", activeTexture),
            // TextureWrapMode
            ("REPEAT", repeatMode),
            ("CLAMP_TO_EDGE", clampToEdge),
            ("MIRRORED_REPEAT", mirroredRepeat),
            // Uniform Types
            ("FLOAT_VEC2", floatVec2),
            ("FLOAT_VEC3", floatVec3),
            ("FLOAT_VEC4", floatVec4),
            ("INT_VEC2", intVec2),
            ("INT_VEC3", intVec3),
            ("INT_VEC4", intVec4),
            ("BOOL", bool),
            ("BOOL_VEC2", boolVec2),
            ("BOOL_VEC3", boolVec3),
            ("BOOL_VEC4", boolVec4),
            ("FLOAT_MAT2", floatMat2),
            ("FLOAT_MAT3", floatMat3),
            ("FLOAT_MAT4", floatMat4),
            ("SAMPLER_2D", sampler2D),
            ("SAMPLER_CUBE", samplerCube),
            // Vertex Arrays
            ("VERTEX_ATTRIB_ARRAY_ENABLED", vertexAttribArrayEnabled),
            ("VERTEX_ATTRIB_ARRAY_SIZE", vertexAttribArraySize),
            ("VERTEX_ATTRIB_ARRAY_STRIDE", vertexAttribArrayStride),
            ("VERTEX_ATTRIB_ARRAY_TYPE", vertexAttribArrayType),
            ("VERTEX_ATTRIB_ARRAY_NORMALIZED", vertexAttribArrayNormalized),
            ("VERTEX_ATTRIB_ARRAY_POINTER", vertexAttribArrayPointer),
            ("VERTEX_ATTRIB_ARRAY_BUFFER_BINDING", vertexAttribArrayBufferBinding),
            // Read Format
            ("IMPLEMENTATION_COLOR_READ_TYPE", implementationColorReadType),
            ("IMPLEMENTATION_COLOR_READ_FORMAT", implementationColorReadFormat),
            // Shader Source
            ("COMPILE_STATUS", compileStatus),
            // Shader Precision-Specified Types
            ("LOW_FLOAT", lowFloat),
            ("MEDIUM_FLOAT", mediumFloat),
            ("HIGH_FLOAT", highFloat),
            ("LOW_INT", lowInt),
            ("MEDIUM_INT", mediumInt),
            ("HIGH_INT", highInt),
            // Framebuffer Object
            ("FRAMEBUFFER", framebuffer),
            ("RENDERBUFFER", renderbuffer),
            ("RGBA4", rgba4),
            ("RGB5_A1", rgb5A1),
            ("RGB565", rgb565),
            ("DEPTH_COMPONENT16", depthComponent16),
            ("STENCIL_INDEX8", stencilIndex8),
            ("DEPTH_STENCIL", depthStencil),
            ("RENDERBUFFER_WIDTH", renderbufferWidth),
            ("RENDERBUFFER_HEIGHT", renderbufferHeight),
            ("RENDERBUFFER_INTERNAL_FORMAT", renderbufferInternalFormat),
            ("RENDERBUFFER_RED_SIZE", renderbufferRedSize),
            ("RENDERBUFFER_GREEN_SIZE", renderbufferGreenSize),
            ("RENDERBUFFER_BLUE_SIZE", renderbufferBlueSize),
            ("RENDERBUFFER_ALPHA_SIZE", renderbufferAlphaSize),
            ("RENDERBUFFER_DEPTH_SIZE", renderbufferDepthSize),
            ("RENDERBUFFER_STENCIL_SIZE", renderbufferStencilSize),
            ("FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE", framebufferAttachmentObjectType),
            ("FRAMEBUFFER_ATTACHMENT_OBJECT_NAME", framebufferAttachmentObjectName),
            ("FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL", framebufferAttachmentTextureLevel),
            ("FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE", framebufferAttachmentTextureCubeMapFace),
            ("COLOR_ATTACHMENT0", colorAttachment0),
            ("DEPTH_ATTACHMENT", depthAttachment),
            ("STENCIL_ATTACHMENT", stencilAttachment),
            ("DEPTH_STENCIL_ATTACHMENT", depthStencilAttachment),
            ("NONE", none),
            ("FRAMEBUFFER_COMPLETE", framebufferComplete),
            ("FRAMEBUFFER_INCOMPLETE_ATTACHMENT", framebufferIncompleteAttachment),
            ("FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT", framebufferIncompleteMissingAttachment),
            ("FRAMEBUFFER_INCOMPLETE_DIMENSIONS", framebufferIncompleteDimensions),
            ("FRAMEBUFFER_UNSUPPORTED", framebufferUnsupported),
            ("FRAMEBUFFER_BINDING", framebufferBinding),
            ("RENDERBUFFER_BINDING", renderbufferBinding),
            ("MAX_RENDERBUFFER_SIZE", maxRenderbufferSize),
            ("INVALID_FRAMEBUFFER_OPERATION", invalidFramebufferOperation),
            // WebGL-specific enums
            ("UNPACK_FLIP_Y_WEBGL", unpackFlipYWebGL),
            ("UNPACK_PREMULTIPLY_ALPHA_WEBGL", unpackPremultiplyAlphaWebGL),
            ("CONTEXT_LOST_WEBGL", contextLostWebGL),
            ("UNPACK_COLORSPACE_CONVERSION_WEBGL", unpackColorspaceConversionWebGL),
            ("BROWSER_DEFAULT_WEBGL", browserDefaultWebGL),
        ]
        for i in 0..<32 {
            entries.append(("TEXTURE\(i)", texture0 + UInt32(i)))
        }
        return entries.map { ($0.0, Double($0.1)) }
    }()

    /// Additional WebGL 2.0 constants installed on `WebGL2RenderingContext`.
    static let webgl2Additional: [(String, Double)] = {
        var entries: [(String, UInt32)] = [
            ("READ_BUFFER", readBuffer),
            ("UNPACK_ROW_LENGTH", unpackRowLength),
            ("UNPACK_SKIP_ROWS", unpackSkipRows),
            ("UNPACK_SKIP_PIXELS", unpackSkipPixels),
            ("PACK_ROW_LENGTH", packRowLength),
            ("PACK_SKIP_ROWS", packSkipRows),
            ("PACK_SKIP_PIXELS", packSkipPixels),
            ("COLOR", color),
            ("DEPTH", depth),
            ("STENCIL", stencil),
            ("RED", red),
            ("RGB8", rgb8),
            ("RGBA8", rgba8),
            ("RGB10_A2", rgb10A2),
            ("TEXTURE_BINDING_3D", textureBinding3D),
            ("UNPACK_SKIP_IMAGES", unpackSkipImages),
            ("UNPACK_IMAGE_HEIGHT", unpackImageHeight),
            ("TEXTURE_3D", texture3D),
            ("TEXTURE_WRAP_R", textureWrapR),
            ("MAX_3D_TEXTURE_SIZE", max3DTextureSize),
            ("UNSIGNED_INT_2_10_10_10_REV", unsignedInt2101010Rev),
            ("MAX_ELEMENTS_VERTICES", maxElementsVertices),
            ("MAX_ELEMENTS_INDICES", maxElementsIndices),
            ("TEXTURE_MIN_LOD", textureMinLod),
            ("TEXTURE_MAX_LOD", textureMaxLod),
            ("TEXTURE_BASE_LEVEL", textureBaseLevel),
            ("TEXTURE_MAX_LEVEL", textureMaxLevel),
            ("MIN", min),
            ("MAX", max),
            ("DEPTH_COMPONENT24", depthComponent24),
            ("MAX_TEXTURE_LOD_BIAS", maxTextureLodBias),
            ("TEXTURE_COMPARE_MODE", textureCompareMode),
            ("TEXTURE_COMPARE_FUNC", textureCompareFunc),
            ("CURRENT_QUERY", currentQuery),
            ("QUERY_RESULT", queryResult),
            ("QUERY_RESULT_AVAILABLE", queryResultAvailable),
            ("STREAM_READ", streamRead),
            ("STREAM_COPY", streamCopy),
            ("STATIC_READ", staticRead),
            ("STATIC_COPY", staticCopy),
            ("DYNAMIC_READ", dynamicRead),
            ("DYNAMIC_COPY", dynamicCopy),
            ("MAX_DRAW_BUFFERS", maxDrawBuffers),
            ("MAX_FRAGMENT_UNIFORM_COMPONENTS", maxFragmentUniformComponents),
            ("MAX_VERTEX_UNIFORM_COMPONENTS", maxVertexUniformComponents),
            ("SAMPLER_3D", sampler3D),
            ("SAMPLER_2D_SHADOW", sampler2DShadow),
            ("FRAGMENT_SHADER_DERIVATIVE_HINT", fragmentShaderDerivativeHint),
            ("PIXEL_PACK_BUFFER", pixelPackBuffer),
            ("PIXEL_UNPACK_BUFFER", pixelUnpackBuffer),
            ("PIXEL_PACK_BUFFER_BINDING", pixelPackBufferBinding),
            ("PIXEL_UNPACK_BUFFER_BINDING", pixelUnpackBufferBinding),
            ("FLOAT_MAT2x3", floatMat2x3),
            ("FLOAT_MAT2x4", floatMat2x4),
            ("FLOAT_MAT3x2", floatMat3x2),
            ("FLOAT_MAT3x4", floatMat3x4),
            ("FLOAT_MAT4x2", floatMat4x2),
            ("FLOAT_MAT4x3", floatMat4x3),
            ("SRGB", srgb),
            ("SRGB8", srgb8),
            ("SRGB8_ALPHA8", srgb8Alpha8),
            ("COMPARE_REF_TO_TEXTURE", compareRefToTexture),
            ("RGBA32F", rgba32f),
            ("RGB32F", rgb32f),
            ("RGBA16F", rgba16f),
            ("RGB16F", rgb16f),
            ("VERTEX_ATTRIB_ARRAY_INTEGER", vertexAttribArrayInteger),
            ("MAX_ARRAY_TEXTURE_LAYERS", maxArrayTextureLayers),
            ("MIN_PROGRAM_TEXEL_OFFSET", minProgramTexelOffset),
            ("MAX_PROGRAM_TEXEL_OFFSET", maxProgramTexelOffset),
            ("MAX_VARYING_COMPONENTS", maxVaryingComponents),
            ("TEXTURE_2D_ARRAY", texture2DArray),
            ("TEXTURE_BINDING_2D_ARRAY", textureBinding2DArray),
            ("R11F_G11F_B10F", r11fG11fB10f),
            ("UNSIGNED_INT_10F_11F_11F_REV", unsignedInt10f11f11fRev),
            ("RGB9_E5", rgb9E5),
            ("UNSIGNED_INT_5_9_9_9_REV", unsignedInt5999Rev),
            ("TRANSFORM_FEEDBACK_BUFFER_MODE", transformFeedbackBufferMode),
            ("MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS", maxTransformFeedbackSeparateComponents),
            ("TRANSFORM_FEEDBACK_VARYINGS", transformFeedbackVaryings),
            ("TRANSFORM_FEEDBACK_BUFFER_START", transformFeedbackBufferStart),
            ("TRANSFORM_FEEDBACK_BUFFER_SIZE", transformFeedbackBufferSize),
            ("TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN", transformFeedbackPrimitivesWritten),
            ("RASTERIZER_DISCARD", rasterizerDiscard),
            ("MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS", maxTransformFeedbackInterleavedComponents),
            ("MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS", maxTransformFeedbackSeparateAttribs),
            ("INTERLEAVED_ATTRIBS", interleavedAttribs),
            ("SEPARATE_ATTRIBS", separateAttribs),
            ("TRANSFORM_FEEDBACK_BUFFER", transformFeedbackBuffer),
            ("TRANSFORM_FEEDBACK_BUFFER_BINDING", transformFeedbackBufferBinding),
            ("RGBA32UI", rgba32ui),
            ("RGB32UI", rgb32ui),
            ("RGBA16UI", rgba16ui),
            ("RGB16UI", rgb16ui),
            ("RGBA8UI", rgba8ui),
            ("RGB8UI", rgb8ui),
            ("RGBA32I", rgba32i),
            ("RGB32I", rgb32i),
            ("RGBA16I", rgba16i),
            ("RGB16I", rgb16i),
            ("RGBA8I", rgba8i),
            ("RGB8I", rgb8i),
            ("RED_INTEGER", redInteger),
            ("RGB_INTEGER", rgbInteger),
            ("RGBA_INTEGER", rgbaInteger),
            ("SAMPLER_2D_ARRAY", sampler2DArray),
            ("SAMPLER_2D_ARRAY_SHADOW", sampler2DArrayShadow),
            ("SAMPLER_CUBE_SHADOW", samplerCubeShadow),
            ("UNSIGNED_INT_VEC2", unsignedIntVec2),
            ("UNSIGNED_INT_VEC3", unsignedIntVec3),
            ("UNSIGNED_INT_VEC4", unsignedIntVec4),
            ("INT_SAMPLER_2D", intSampler2D),
            ("INT_SAMPLER_3D", intSampler3D),
            ("INT_SAMPLER_CUBE", intSamplerCube),
            ("INT_SAMPLER_2D_ARRAY", intSampler2DArray),
            ("UNSIGNED_INT_SAMPLER_2D", unsignedIntSampler2D),
            ("UNSIGNED_INT_SAMPLER_3D", unsignedIntSampler3D),
            ("UNSIGNED_INT_SAMPLER_CUBE", unsignedIntSamplerCube),
            ("UNSIGNED_INT_SAMPLER_2D_ARRAY", unsignedIntSampler2DArray),
            ("DEPTH_COMPONENT32F", depthComponent32f),
            ("DEPTH32F_STENCIL8", depth32fStencil8),
            ("FLOAT_32_UNSIGNED_INT_24_8_REV", float32UnsignedInt248Rev),
            ("FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING", framebufferAttachmentColorEncoding),
            ("FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE", framebufferAttachmentComponentType),
            ("FRAMEBUFFER_ATTACHMENT_RED_SIZE", framebufferAttachmentRedSize),
            ("FRAMEBUFFER_ATTACHMENT_GREEN_SIZE", framebufferAttachmentGreenSize),
            ("FRAMEBUFFER_ATTACHMENT_BLUE_SIZE", framebufferAttachmentBlueSize),
            ("FRAMEBUFFER_ATTACHMENT_ALPHA_SIZE", framebufferAttachmentAlphaSize),
            ("FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE", framebufferAttachmentDepthSize),
            ("FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE", framebufferAttachmentStencilSize),
            ("FRAMEBUFFER_DEFAULT", framebufferDefault),
            ("UNSIGNED_NORMALIZED", unsignedNormalized),
            ("DRAW_FRAMEBUFFER_BINDING", drawFramebufferBinding),
            ("READ_FRAMEBUFFER", readFramebuffer),
            ("DRAW_FRAMEBUFFER", drawFramebuffer),
            ("READ_FRAMEBUFFER_BINDING", readFramebufferBinding),
            ("RENDERBUFFER_SAMPLES", renderbufferSamples),
            ("FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER", framebufferAttachmentTextureLayer),
            ("MAX_COLOR_ATTACHMENTS", maxColorAttachments),
            ("FRAMEBUFFER_INCOMPLETE_MULTISAMPLE", framebufferIncompleteMultisample),
            ("MAX_SAMPLES", maxSamples),
            ("HALF_FLOAT", halfFloat),
            ("RG", rg),
            ("RG_INTEGER", rgInteger),
            ("R8", r8),
            ("RG8", rg8),
            ("R16F", r16f),
            ("R32F", r32f),
            ("RG16F", rg16f),
            ("RG32F", rg32f),
            ("R8I", r8i),
            ("R8UI", r8ui),
            ("R16I", r16i),
            ("R16UI", r16ui),
            ("R32I", r32i),
            ("R32UI", r32ui),
            ("RG8I", rg8i),
            ("RG8UI", rg8ui),
            ("RG16I", rg16i),
            ("RG16UI", rg16ui),
            ("RG32I", rg32i),
            ("RG32UI", rg32ui),
            ("VERTEX_ARRAY_BINDING", vertexArrayBinding),
            ("R8_SNORM", r8Snorm),
            ("RG8_SNORM", rg8Snorm),
            ("RGB8_SNORM", rgb8Snorm),
            ("RGBA8_SNORM", rgba8Snorm),
            ("SIGNED_NORMALIZED", signedNormalized),
            ("COPY_READ_BUFFER", copyReadBuffer),
            ("COPY_WRITE_BUFFER", copyWriteBuffer),
            ("COPY_READ_BUFFER_BINDING", copyReadBufferBinding),
            ("COPY_WRITE_BUFFER_BINDING", copyWriteBufferBinding),
            ("UNIFORM_BUFFER", uniformBuffer),
            ("UNIFORM_BUFFER_BINDING", uniformBufferBinding),
            ("UNIFORM_BUFFER_START", uniformBufferStart),
            ("UNIFORM_BUFFER_SIZE", uniformBufferSize),
            ("MAX_VERTEX_UNIFORM_BLOCKS", maxVertexUniformBlocks),
            ("MAX_FRAGMENT_UNIFORM_BLOCKS", maxFragmentUniformBlocks),
            ("MAX_COMBINED_UNIFORM_BLOCKS", maxCombinedUniformBlocks),
            ("MAX_UNIFORM_BUFFER_BINDINGS", maxUniformBufferBindings),
            ("MAX_UNIFORM_BLOCK_SIZE", maxUniformBlockSize),
            ("MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS", maxCombinedVertexUniformComponents),
            ("MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS", maxCombinedFragmentUniformComponents),
            ("UNIFORM_BUFFER_OFFSET_ALIGNMENT", uniformBufferOffsetAlignment),
            ("ACTIVE_UNIFORM_BLOCKS", activeUniformBlocks),
            ("UNIFORM_TYPE", uniformType),
            ("UNIFORM_SIZE", uniformSize),
            ("UNIFORM_BLOCK_INDEX", uniformBlockIndex),
            ("UNIFORM_OFFSET", uniformOffset),
            ("UNIFORM_ARRAY_STRIDE", uniformArrayStride),
            ("UNIFORM_MATRIX_STRIDE", uniformMatrixStride),
            ("UNIFORM_IS_ROW_MAJOR", uniformIsRowMajor),
            ("UNIFORM_BLOCK_BINDING", uniformBlockBinding),
            ("UNIFORM_BLOCK_DATA_SIZE", uniformBlockDataSize),
            ("UNIFORM_BLOCK_ACTIVE_UNIFORMS", uniformBlockActiveUniforms),
            ("UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES", uniformBlockActiveUniformIndices),
            ("UNIFORM_BLOCK_REFERENCED_BY_VERTEX_SHADER", uniformBlockReferencedByVertexShader),
            ("UNIFORM_BLOCK_REFERENCED_BY_FRAGMENT_SHADER", uniformBlockReferencedByFragmentShader),
            ("INVALID_INDEX", invalidIndex),
            ("MAX_VERTEX_OUTPUT_COMPONENTS", maxVertexOutputComponents),
            ("MAX_FRAGMENT_INPUT_COMPONENTS", maxFragmentInputComponents),
            ("MAX_SERVER_WAIT_TIMEOUT", maxServerWaitTimeout),
            ("OBJECT_TYPE", objectType),
            ("SYNC_CONDITION", syncCondition),
            ("SYNC_STATUS", syncStatus),
            ("SYNC_FLAGS", syncFlags),
            ("SYNC_FENCE", syncFence),
            ("SYNC_GPU_COMMANDS_COMPLETE", syncGpuCommandsComplete),
            ("UNSIGNALED", unsignaled),
            ("SIGNALED", signaled),
            ("ALREADY_SIGNALED", alreadySignaled),
            ("TIMEOUT_EXPIRED", timeoutExpired),
            ("CONDITION_SATISFIED", conditionSatisfied),
            ("WAIT_FAILED", waitFailed),
            ("SYNC_FLUSH_COMMANDS_BIT", syncFlushCommandsBit),
            ("VERTEX_ATTRIB_ARRAY_DIVISOR", vertexAttribArrayDivisor),
            ("ANY_SAMPLES_PASSED", anySamplesPassed),
            ("ANY_SAMPLES_PASSED_CONSERVATIVE", anySamplesPassedConservative),
            ("SAMPLER_BINDING", samplerBinding),
            ("RGB10_A2UI", rgb10A2ui),
            ("INT_2_10_10_10_REV", int2101010Rev),
            ("TRANSFORM_FEEDBACK", transformFeedback),
            ("TRANSFORM_FEEDBACK_PAUSED", transformFeedbackPaused),
            ("TRANSFORM_FEEDBACK_ACTIVE", transformFeedbackActive),
            ("TRANSFORM_FEEDBACK_BINDING", transformFeedbackBinding),
            ("TEXTURE_IMMUTABLE_FORMAT", textureImmutableFormat),
            ("MAX_ELEMENT_INDEX", maxElementIndex),
            ("TEXTURE_IMMUTABLE_LEVELS", textureImmutableLevels),
            ("UNSIGNED_INT_24_8", unsignedInt248),
            ("DEPTH24_STENCIL8", depth24Stencil8),
            ("MAX_CLIENT_WAIT_TIMEOUT_WEBGL", maxClientWaitTimeoutWebGL),
        ]
        for i in 0..<16 {
            entries.append(("DRAW_BUFFER\(i)", drawBuffer0 + UInt32(i)))
            if i > 0 {
                entries.append(("COLOR_ATTACHMENT\(i)", colorAttachment0 + UInt32(i)))
            }
        }
        var result = entries.map { ($0.0, Double($0.1)) }
        result.append(("TIMEOUT_IGNORED", -1))
        return result
    }()

    static let webgl2: [(String, Double)] = webgl1 + webgl2Additional
}
