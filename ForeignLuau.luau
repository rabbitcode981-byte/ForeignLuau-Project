--!strict
-- ForeignLuau: a deliberately cumbersome, strict C-flavored runtime for Luau.
-- This is a checked simulation over Luau tables, not native memory or a security boundary.
--!native
--!optimize 2
-- These are Luau source directives; ForeignLuau.optimize() cannot change compiler settings.

export type TypeDescriptor = {
	name: string,
	kind: "integer" | "float" | "boolean" | "char" | "string" | "struct" | "array" | "alias",
	bits: number?,
	signed: boolean?,
	base: TypeDescriptor?,
	fields: {[string]: TypeDescriptor}?,
	fieldOrder: {string}?,
	elementType: TypeDescriptor?,
	length: number?,
}

export type Pointer = {
	arena: any,
	blockId: number,
	index: number,
	elementType: TypeDescriptor,
}

export type ArenaStats = {
	activeAllocations: number,
	totalAllocations: number,
	bytesInUse: number,
	peakBytes: number,
}

export type TypeLayout = {
	name: string,
	size: number,
	alignment: number,
	fieldOffsets: {[string]: number},
}

export type OptimizationFlag = "-O0" | "-O1" | "-O2" | "-O3"

export type OptimizationProfile = {
	flag: OptimizationFlag,
	level: number,
	strictValidation: boolean,
	typeResolutionCache: boolean,
	layoutCache: boolean,
	integerBoundsCache: boolean,
	cachedSchemaPlans: boolean,
}

export type StructBuilder = {
	field: (self: StructBuilder, fieldName: string, fieldType: TypeDescriptor) -> StructBuilder,
	seal: (self: StructBuilder) -> TypeDescriptor,
}

export type Arena = {
	malloc: (self: Arena, typeDescriptor: TypeDescriptor, initialValue: any) -> Pointer,
	calloc: (self: Arena, typeDescriptor: TypeDescriptor, count: number) -> Pointer,
	offset: (self: Arena, pointer: Pointer, elements: number) -> Pointer,
	read: (self: Arena, pointer: Pointer) -> any,
	write: (self: Arena, pointer: Pointer, value: any) -> (),
	getField: (self: Arena, pointer: Pointer, fieldName: string) -> any,
	setField: (self: Arena, pointer: Pointer, fieldName: string, value: any) -> (),
	free: (self: Arena, pointer: Pointer) -> (),
	stats: (self: Arena) -> ArenaStats,
	setOptimizationFlag: (self: Arena, flag: OptimizationFlag, warmType: TypeDescriptor?) -> OptimizationProfile,
	getOptimizationFlag: (self: Arena) -> OptimizationFlag,
	close: (self: Arena) -> (),
}

export type PrimitiveTypes = {
	i8: TypeDescriptor,
	u8: TypeDescriptor,
	i16: TypeDescriptor,
	u16: TypeDescriptor,
	i32: TypeDescriptor,
	u32: TypeDescriptor,
	i64: TypeDescriptor,
	u64: TypeDescriptor,
	f32: TypeDescriptor,
	f64: TypeDescriptor,
	bool: TypeDescriptor,
	char: TypeDescriptor,
	string: TypeDescriptor,
}

export type ForeignLuauAPI = {
	Types: PrimitiveTypes,
	typedef: (name: string, baseType: TypeDescriptor) -> TypeDescriptor,
	struct: (name: string, fields: {[string]: TypeDescriptor}, fieldOrder: {string}?) -> TypeDescriptor,
	beginStruct: (name: string) -> StructBuilder,
	array: (elementType: TypeDescriptor, length: number) -> TypeDescriptor,
	normalize: (typeDescriptor: TypeDescriptor, value: any) -> any,
	zero: (typeDescriptor: TypeDescriptor) -> any,
	layout: (typeDescriptor: TypeDescriptor) -> TypeLayout,
	sizeof: (typeDescriptor: TypeDescriptor) -> number,
	cast: (typeDescriptor: TypeDescriptor, value: any) -> any,
	optimize: (flag: OptimizationFlag, warmType: TypeDescriptor?) -> OptimizationProfile,
	getOptimizationFlag: () -> OptimizationFlag,
	newArena: () -> Arena,
}

local ForeignLuau = {} :: ForeignLuauAPI

local optimizationLevels: {[string]: number} = {
	["-O0"] = 0,
	["-O1"] = 1,
	["-O2"] = 2,
	["-O3"] = 3,
}

type OptimizationContext = {
	flag: OptimizationFlag,
	level: number,
	resolvedTypeCache: {[any]: any},
	integerBoundsCache: {[any]: any},
	structFieldPlanCache: {[any]: any},
	layoutCache: {[any]: any},
}

local function newOptimizationContext(flag: OptimizationFlag): OptimizationContext
	local level = optimizationLevels[flag]
	assert(level ~= nil, "ForeignLuau: unsupported optimization flag")
	return {
		flag = flag,
		level = level,
		resolvedTypeCache = setmetatable({}, { __mode = "k" }),
		integerBoundsCache = setmetatable({}, { __mode = "k" }),
		structFieldPlanCache = setmetatable({}, { __mode = "k" }),
		layoutCache = setmetatable({}, { __mode = "k" }),
	}
end

-- This profile is the default for standalone APIs and newly created arenas.
local defaultOptimizationContext = newOptimizationContext("-O2")

local registeredTypes: {[any]: boolean} = {}
local reservedNames: {[string]: boolean} = {}

local function registerType(descriptor: TypeDescriptor): TypeDescriptor
	assert(not reservedNames[descriptor.name], "ForeignLuau: type name already registered: " .. descriptor.name)
	reservedNames[descriptor.name] = true
	local frozenDescriptor = table.freeze(descriptor)
	registeredTypes[frozenDescriptor] = true
	return frozenDescriptor
end

local function primitive(name: string, kind: "integer" | "float" | "boolean" | "char" | "string", bits: number?, signed: boolean?): TypeDescriptor
	return registerType({
		name = name,
		kind = kind,
		bits = bits,
		signed = signed,
	})
end

ForeignLuau.Types = table.freeze({
	i8 = primitive("i8", "integer", 8, true),
	u8 = primitive("u8", "integer", 8, false),
	i16 = primitive("i16", "integer", 16, true),
	u16 = primitive("u16", "integer", 16, false),
	i32 = primitive("i32", "integer", 32, true),
	u32 = primitive("u32", "integer", 32, false),
	i64 = primitive("i64", "integer", 64, true),
	u64 = primitive("u64", "integer", 64, false),
	f32 = primitive("f32", "float", 32, true),
	f64 = primitive("f64", "float", 64, true),
	bool = primitive("bool", "boolean"),
	char = primitive("char", "char"),
	string = primitive("string", "string"),
})

local function resolveType(typeDescriptor: TypeDescriptor, context: OptimizationContext?): TypeDescriptor
	assert(type(typeDescriptor) == "table" and registeredTypes[typeDescriptor] == true,
		"ForeignLuau: expected a registered, immutable type descriptor")
	local activeContext = context or defaultOptimizationContext
	if activeContext.level >= 1 then
		local cached = activeContext.resolvedTypeCache[typeDescriptor]
		if cached ~= nil then
			return cached
		end
	end
	local current = typeDescriptor
	local seen: {[any]: boolean} = {}
	while current.kind == "alias" do
		assert(not seen[current], "ForeignLuau: cyclic typedef")
		seen[current] = true
		local base = current.base
		assert(type(base) == "table" and registeredTypes[base] == true,
			"ForeignLuau: typedef has an invalid base type")
		current = base
	end
	if activeContext.level >= 1 then
		activeContext.resolvedTypeCache[typeDescriptor] = current
		for alias in pairs(seen) do
			activeContext.resolvedTypeCache[alias] = current
		end
	end
	return current
end

local function validateTypeName(name: string)
	assert(type(name) == "string" and string.match(name, "^[%a_][%w_]*$"),
		"ForeignLuau: type names must be valid C-style identifiers")
	assert(not reservedNames[name], "ForeignLuau: type name already registered: " .. name)
end

function ForeignLuau.typedef(name: string, baseType: TypeDescriptor): TypeDescriptor
	validateTypeName(name)
	resolveType(baseType)
	return registerType({
		name = name,
		kind = "alias",
		base = baseType,
	})
end

function ForeignLuau.struct(name: string, fields: {[string]: TypeDescriptor}, fieldOrder: {string}?): TypeDescriptor
	-- Map-only declarations use deterministic sorted order; the builder supplies declaration order.
	validateTypeName(name)
	assert(type(fields) == "table", "ForeignLuau: struct fields must be a table")
	local copiedFields: {[string]: TypeDescriptor} = {}
	local fieldCount = 0
	for fieldName, fieldType in pairs(fields) do
		assert(type(fieldName) == "string" and string.match(fieldName, "^[%a_][%w_]*$"),
			"ForeignLuau: field names must be valid C-style identifiers")
		resolveType(fieldType)
		copiedFields[fieldName] = fieldType
		fieldCount += 1
	end
	assert(fieldCount > 0, "ForeignLuau: empty structs are not permitted")

	local copiedOrder = {}
	if fieldOrder ~= nil then
		assert(type(fieldOrder) == "table", "ForeignLuau: field order must be an array")
		local listedCount = 0
		for index in pairs(fieldOrder) do
			assert(type(index) == "number" and index % 1 == 0 and index >= 1 and index <= fieldCount,
				"ForeignLuau: field order contains an invalid index")
			listedCount += 1
		end
		assert(listedCount == fieldCount, "ForeignLuau: field order must list every field exactly once")
		local seenFields = {}
		for index = 1, fieldCount do
			local fieldName = fieldOrder[index]
			assert(type(fieldName) == "string" and copiedFields[fieldName] ~= nil and not seenFields[fieldName],
				"ForeignLuau: field order contains a missing or duplicate field")
			seenFields[fieldName] = true
			copiedOrder[index] = fieldName
		end
	else
		for fieldName in pairs(copiedFields) do
			table.insert(copiedOrder, fieldName)
		end
		table.sort(copiedOrder)
	end

	return registerType({
		name = name,
		kind = "struct",
		fields = table.freeze(copiedFields),
		fieldOrder = table.freeze(copiedOrder),
	})
end

-- Procedural schema assembly: declare, append fields in steps, then seal once.
local StructBuilder = {}
StructBuilder.__index = StructBuilder
local builderStates: {[any]: any} = setmetatable({}, { __mode = "k" })

function ForeignLuau.beginStruct(name: string): StructBuilder
	validateTypeName(name)
	local builder = setmetatable({}, StructBuilder)
	builderStates[builder] = { name = name, fields = {}, fieldOrder = {}, sealed = false }
	return table.freeze(builder) :: StructBuilder
end

function StructBuilder:field(fieldName: string, fieldType: TypeDescriptor): StructBuilder
	local state = builderStates[self]
	assert(state ~= nil and not state.sealed, "ForeignLuau: invalid or sealed struct builder")
	assert(type(fieldName) == "string" and string.match(fieldName, "^[%a_][%w_]*$"),
		"ForeignLuau: field names must be valid C-style identifiers")
	assert(state.fields[fieldName] == nil, "ForeignLuau: duplicate field '" .. fieldName .. "'")
	resolveType(fieldType)
	state.fields[fieldName] = fieldType
	table.insert(state.fieldOrder, fieldName)
	return self
end

function StructBuilder:seal(): TypeDescriptor
	local state = builderStates[self]
	assert(state ~= nil and not state.sealed, "ForeignLuau: struct builder can only be sealed once")
	state.sealed = true
	return ForeignLuau.struct(state.name, state.fields, state.fieldOrder)
end

table.freeze(StructBuilder)

local nextArrayTypeId = 0
function ForeignLuau.array(elementType: TypeDescriptor, length: number): TypeDescriptor
	resolveType(elementType)
	assert(type(length) == "number" and length >= 1 and length % 1 == 0 and length <= 100000,
		"ForeignLuau: fixed array length must be a positive whole number up to 100000")
	nextArrayTypeId += 1
	return registerType({
		name = string.format("@array#%d", nextArrayTypeId),
		kind = "array",
		elementType = elementType,
		length = length,
	})
end

local MAX_SAFE_INTEGER = 9007199254740991

local function isFiniteNumber(value: any): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function getStructFieldPlan(resolvedType: TypeDescriptor, context: OptimizationContext?): any
	local activeContext = context or defaultOptimizationContext
	if activeContext.level < 3 then
		return nil
	end
	local cached = activeContext.structFieldPlanCache[resolvedType]
	if cached ~= nil then
		return cached
	end
	local plan = {}
	for _, fieldName in ipairs(resolvedType.fieldOrder :: {string}) do
		table.insert(plan, {
			name = fieldName,
			type = (resolvedType.fields :: {[string]: TypeDescriptor})[fieldName],
		})
	end
	for _, entry in ipairs(plan) do
		table.freeze(entry)
	end
	local frozenPlan = table.freeze(plan)
	activeContext.structFieldPlanCache[resolvedType] = frozenPlan
	return frozenPlan
end

local function integerBounds(typeDescriptor: TypeDescriptor, context: OptimizationContext?): (number, number)
	local activeContext = context or defaultOptimizationContext
	local resolved = resolveType(typeDescriptor, activeContext)
	assert(resolved.kind == "integer", "ForeignLuau: integer bounds requested for non-integer type")
	if activeContext.level >= 2 then
		local cached = activeContext.integerBoundsCache[resolved]
		if cached ~= nil then
			return cached.minimum, cached.maximum
		end
	end
	local bits = resolved.bits :: number
	local minimum: number
	local maximum: number
	if bits == 64 then
		-- Luau numbers are doubles: accept only exactly representable integer inputs.
		if resolved.signed then
			minimum, maximum = -MAX_SAFE_INTEGER, MAX_SAFE_INTEGER
		else
			minimum, maximum = 0, MAX_SAFE_INTEGER
		end
	elseif resolved.signed then
		local limit = 2 ^ (bits - 1)
		minimum, maximum = -limit, limit - 1
	else
		minimum, maximum = 0, 2 ^ bits - 1
	end
	if activeContext.level >= 2 then
		activeContext.integerBoundsCache[resolved] = { minimum = minimum, maximum = maximum }
	end
	return minimum, maximum
end

local normalize: (TypeDescriptor, any, OptimizationContext?) -> any

normalize = function(typeDescriptor: TypeDescriptor, value: any, context: OptimizationContext?): any
	local activeContext = context or defaultOptimizationContext
	local resolved = resolveType(typeDescriptor, activeContext)
	if resolved.kind == "integer" then
		assert(isFiniteNumber(value) and value % 1 == 0,
			"ForeignLuau: " .. typeDescriptor.name .. " requires a finite whole number")
		local minimum, maximum = integerBounds(typeDescriptor, activeContext)
		assert(value >= minimum and value <= maximum,
			string.format("ForeignLuau: %s value %s is outside [%s, %s]; use cast() explicitly to narrow", typeDescriptor.name, tostring(value), tostring(minimum), tostring(maximum)))
		return value
	elseif resolved.kind == "float" then
		assert(isFiniteNumber(value), "ForeignLuau: " .. typeDescriptor.name .. " requires a finite number")
		return value
	elseif resolved.kind == "boolean" then
		assert(type(value) == "boolean", "ForeignLuau: bool requires a boolean")
		return value
	elseif resolved.kind == "char" then
		assert(type(value) == "string" and #value == 1, "ForeignLuau: char requires exactly one byte")
		return value
	elseif resolved.kind == "string" then
		assert(type(value) == "string", "ForeignLuau: string requires a string")
		return value
	elseif resolved.kind == "struct" then
		assert(type(value) == "table", "ForeignLuau: " .. resolved.name .. " requires a table initializer")
		local fields = resolved.fields :: {[string]: TypeDescriptor}
		local result = {}
		local plan = getStructFieldPlan(resolved, activeContext)
		if plan ~= nil then
			for _, entry in ipairs(plan) do
				local fieldName = entry.name
				assert(value[fieldName] ~= nil,
					"ForeignLuau: missing required field '" .. fieldName .. "' in " .. resolved.name)
				result[fieldName] = normalize(entry.type, value[fieldName], activeContext)
			end
		else
			for fieldName, fieldType in pairs(fields) do
				assert(value[fieldName] ~= nil,
					"ForeignLuau: missing required field '" .. fieldName .. "' in " .. resolved.name)
				result[fieldName] = normalize(fieldType, value[fieldName], activeContext)
			end
		end
		for fieldName in pairs(value) do
			assert(fields[fieldName] ~= nil,
				"ForeignLuau: unknown field '" .. tostring(fieldName) .. "' in " .. resolved.name)
		end
		return result
	elseif resolved.kind == "array" then
		assert(type(value) == "table", "ForeignLuau: " .. resolved.name .. " requires a table initializer")
		local length = resolved.length :: number
		local elementType = resolved.elementType :: TypeDescriptor
		local itemCount = 0
		for key in pairs(value) do
			assert(type(key) == "number" and key % 1 == 0 and key >= 1 and key <= length,
				"ForeignLuau: array initializer contains an invalid index")
			itemCount += 1
		end
		assert(itemCount == length, "ForeignLuau: array initializer must contain exactly " .. tostring(length) .. " elements")
		local result = table.create(length)
		for index = 1, length do
			assert(value[index] ~= nil, "ForeignLuau: array initializer is sparse at index " .. tostring(index))
			result[index] = normalize(elementType, value[index], activeContext)
		end
		return result
	end
	error("ForeignLuau: unsupported type kind " .. tostring(resolved.kind))
end

local function zeroValue(typeDescriptor: TypeDescriptor, context: OptimizationContext): any
	local resolved = resolveType(typeDescriptor, context)
	if resolved.kind == "integer" or resolved.kind == "float" then
		return 0
	elseif resolved.kind == "boolean" then
		return false
	elseif resolved.kind == "char" then
		return "\0"
	elseif resolved.kind == "string" then
		return ""
	elseif resolved.kind == "struct" then
		local result = {}
		for _, fieldName in ipairs(resolved.fieldOrder :: {string}) do
			local fieldType = (resolved.fields :: {[string]: TypeDescriptor})[fieldName]
			result[fieldName] = zeroValue(fieldType, context)
		end
		return result
	elseif resolved.kind == "array" then
		local result = table.create(resolved.length :: number)
		for index = 1, resolved.length :: number do
			result[index] = zeroValue(resolved.elementType :: TypeDescriptor, context)
		end
		return result
	end
	error("ForeignLuau: cannot zero-initialize type kind " .. tostring(resolved.kind))
end

function ForeignLuau.zero(typeDescriptor: TypeDescriptor): any
	return zeroValue(typeDescriptor, defaultOptimizationContext)
end

ForeignLuau.normalize = function(typeDescriptor: TypeDescriptor, value: any): any
	return normalize(typeDescriptor, value, defaultOptimizationContext)
end

local function alignUp(value: number, alignment: number): number
	return math.ceil(value / alignment) * alignment
end

local function calculateLayout(typeDescriptor: TypeDescriptor, context: OptimizationContext?): any
	local activeContext = context or defaultOptimizationContext
	if activeContext.level >= 1 then
		local cached = activeContext.layoutCache[typeDescriptor]
		if cached ~= nil then
			return cached
		end
	end
	local resolved = resolveType(typeDescriptor, activeContext)
	local size: number
	local alignment: number
	local offsets = {}
	if resolved.kind == "integer" or resolved.kind == "float" then
		size = (resolved.bits :: number) / 8
		alignment = math.min(size, 8)
	elseif resolved.kind == "boolean" or resolved.kind == "char" then
		size = 1
		alignment = 1
	elseif resolved.kind == "string" then
		-- Model a string as an opaque pointer slot for layout estimates.
		size = 8
		alignment = 8
	elseif resolved.kind == "array" then
		local elementLayout = calculateLayout(resolved.elementType :: TypeDescriptor, activeContext)
		alignment = elementLayout.alignment
		size = elementLayout.size * (resolved.length :: number)
	elseif resolved.kind == "struct" then
		local fields = resolved.fields :: {[string]: TypeDescriptor}
		local names = resolved.fieldOrder :: {string}
		local cursor = 0
		alignment = 1
		for _, fieldName in ipairs(names) do
			local fieldLayout = calculateLayout(fields[fieldName], activeContext)
			cursor = alignUp(cursor, fieldLayout.alignment)
			offsets[fieldName] = cursor
			cursor += fieldLayout.size
			alignment = math.max(alignment, fieldLayout.alignment)
		end
		size = alignUp(cursor, alignment)
	else
		error("ForeignLuau: cannot lay out type kind " .. tostring(resolved.kind))
	end
	assert(size >= 1 and size < math.huge, "ForeignLuau: type layout exceeds supported size")
	local result = table.freeze({
		name = typeDescriptor.name,
		size = size,
		alignment = alignment,
		fieldOffsets = table.freeze(offsets),
	})
	if activeContext.level >= 1 then
		activeContext.layoutCache[typeDescriptor] = result
	end
	return result
end

function ForeignLuau.layout(typeDescriptor: TypeDescriptor): TypeLayout
	return calculateLayout(typeDescriptor, defaultOptimizationContext) :: TypeLayout
end

function ForeignLuau.sizeof(typeDescriptor: TypeDescriptor): number
	return calculateLayout(typeDescriptor, defaultOptimizationContext).size
end

local function warmType(typeDescriptor: TypeDescriptor, context: OptimizationContext, visited: {[any]: boolean})
	local resolved = resolveType(typeDescriptor, context)
	if visited[resolved] then
		return
	end
	visited[resolved] = true
	if context.level >= 1 then
		calculateLayout(typeDescriptor, context)
	end
	if resolved.kind == "integer" and context.level >= 2 then
		integerBounds(typeDescriptor, context)
	elseif resolved.kind == "struct" then
		if context.level >= 3 then
			getStructFieldPlan(resolved, context)
		end
		for _, fieldType in pairs(resolved.fields :: {[string]: TypeDescriptor}) do
			warmType(fieldType, context, visited)
		end
	elseif resolved.kind == "array" then
		warmType(resolved.elementType :: TypeDescriptor, context, visited)
	end
end

-- These profiles select per-context caches; they do not compile or rewrite Luau code.
local function makeOptimizationProfile(context: OptimizationContext): OptimizationProfile
	return table.freeze({
		flag = context.flag,
		level = context.level,
		strictValidation = true,
		typeResolutionCache = context.level >= 1,
		layoutCache = context.level >= 1,
		integerBoundsCache = context.level >= 2,
		cachedSchemaPlans = context.level >= 3,
	})
end

function ForeignLuau.optimize(flag: OptimizationFlag, warmTypeDescriptor: TypeDescriptor?): OptimizationProfile
	local context = newOptimizationContext(flag)
	if warmTypeDescriptor ~= nil then
		warmType(warmTypeDescriptor, context, {})
	end
	defaultOptimizationContext = context
	return makeOptimizationProfile(context)
end

function ForeignLuau.getOptimizationFlag(): OptimizationFlag
	return defaultOptimizationContext.flag
end

function ForeignLuau.cast(typeDescriptor: TypeDescriptor, value: any): any
	local resolved = resolveType(typeDescriptor, defaultOptimizationContext)
	if resolved.kind ~= "integer" then
		return normalize(typeDescriptor, value, defaultOptimizationContext)
	end
	assert(isFiniteNumber(value), "ForeignLuau: cast source must be a finite number")
	local truncated = if value < 0 then math.ceil(value) else math.floor(value)
	local bits = resolved.bits :: number
	if bits == 64 then
		-- Avoid pretending a double can represent arbitrary 64-bit C integers.
		return normalize(typeDescriptor, truncated, defaultOptimizationContext)
	end
	local modulus = 2 ^ bits
	local narrowed = truncated % modulus
	if resolved.signed and narrowed >= modulus / 2 then
		narrowed -= modulus
	end
	return normalize(typeDescriptor, narrowed, defaultOptimizationContext)
end

local Arena = {}
Arena.__index = Arena
local arenaStates: {[any]: any} = setmetatable({}, { __mode = "k" })
local pointerInfo: {[any]: any} = setmetatable({}, { __mode = "k" })

local function stateFor(arena: any): any
	local state = arenaStates[arena]
	assert(state ~= nil, "ForeignLuau: invalid arena receiver")
	assert(not state.closed, "ForeignLuau: arena is closed")
	return state
end

local function makePointer(arena: any, blockId: number, index: number, typeDescriptor: TypeDescriptor): Pointer
	local pointer = table.freeze({
		arena = arena,
		blockId = blockId,
		index = index,
		elementType = typeDescriptor,
	})
	pointerInfo[pointer] = {
		arena = arena,
		blockId = blockId,
		index = index,
		elementType = typeDescriptor,
	}
	return pointer
end

local function validatePointer(arena: any, pointer: Pointer): (any, any, any)
	local state = stateFor(arena)
	local info = pointerInfo[pointer]
	assert(info ~= nil and info.arena == arena, "ForeignLuau: invalid or foreign pointer")
	local block = state.blocks[info.blockId]
	assert(block ~= nil and not block.freed, "ForeignLuau: use after free")
	assert(info.index >= 1 and info.index <= block.count, "ForeignLuau: pointer out of bounds")
	return state, block, info
end

function ForeignLuau.newArena(): Arena
	local arena = setmetatable({}, Arena)
	arenaStates[arena] = {
		blocks = {},
		nextBlockId = 1,
		closed = false,
		activeAllocations = 0,
		totalAllocations = 0,
		bytesInUse = 0,
		peakBytes = 0,
		optimization = newOptimizationContext(defaultOptimizationContext.flag),
	}
	return table.freeze(arena) :: Arena
end

function Arena:setOptimizationFlag(flag: OptimizationFlag, warmTypeDescriptor: TypeDescriptor?): OptimizationProfile
	local state = stateFor(self)
	local context = newOptimizationContext(flag)
	if warmTypeDescriptor ~= nil then
		warmType(warmTypeDescriptor, context, {})
	end
	state.optimization = context
	return makeOptimizationProfile(context)
end

function Arena:getOptimizationFlag(): OptimizationFlag
	return stateFor(self).optimization.flag
end

function Arena:malloc(typeDescriptor: TypeDescriptor, initialValue: any): Pointer
	local state = stateFor(self)
	resolveType(typeDescriptor, state.optimization)
	assert(initialValue ~= nil, "ForeignLuau: malloc requires an explicit initializer; use zero() or calloc() deliberately")
	local normalizedValue = normalize(typeDescriptor, initialValue, state.optimization)
	local byteSize = calculateLayout(typeDescriptor, state.optimization).size
	assert(byteSize <= 67108864 and state.bytesInUse + byteSize <= 67108864,
		"ForeignLuau: arena 64 MiB allocation budget exceeded")
	local id = state.nextBlockId
	state.nextBlockId += 1
	state.blocks[id] = {
		type = typeDescriptor,
		cells = { normalizedValue },
		count = 1,
		byteSize = byteSize,
		freed = false,
	}
	state.activeAllocations += 1
	state.totalAllocations += 1
	state.bytesInUse += byteSize
	state.peakBytes = math.max(state.peakBytes, state.bytesInUse)
	return makePointer(self, id, 1, typeDescriptor)
end

function Arena:calloc(typeDescriptor: TypeDescriptor, count: number): Pointer
	local state = stateFor(self)
	resolveType(typeDescriptor, state.optimization)
	assert(isFiniteNumber(count) and count >= 1 and count % 1 == 0,
		"ForeignLuau: calloc count must be a positive whole number")
	assert(count <= 100000, "ForeignLuau: calloc count exceeds the 100000-element safety limit")
	local byteSize = calculateLayout(typeDescriptor, state.optimization).size * count
	assert(byteSize <= 67108864 and state.bytesInUse + byteSize <= 67108864,
		"ForeignLuau: arena 64 MiB allocation budget exceeded")
	local id = state.nextBlockId
	state.nextBlockId += 1
	local cells = table.create(count)
	for index = 1, count do
		cells[index] = zeroValue(typeDescriptor, state.optimization)
	end
	state.blocks[id] = {
		type = typeDescriptor,
		cells = cells,
		count = count,
		byteSize = byteSize,
		freed = false,
	}
	state.activeAllocations += 1
	state.totalAllocations += 1
	state.bytesInUse += byteSize
	state.peakBytes = math.max(state.peakBytes, state.bytesInUse)
	return makePointer(self, id, 1, typeDescriptor)
end

function Arena:offset(pointer: Pointer, elements: number): Pointer
	local _state, block, info = validatePointer(self, pointer)
	assert(isFiniteNumber(elements) and elements % 1 == 0,
		"ForeignLuau: pointer offset must be a finite whole number")
	local newIndex = info.index + elements
	assert(newIndex >= 1 and newIndex <= block.count, "ForeignLuau: pointer arithmetic out of bounds")
	return makePointer(self, info.blockId, newIndex, info.elementType)
end

local function cloneValue(typeDescriptor: TypeDescriptor, value: any, context: OptimizationContext?): any
	local activeContext = context or defaultOptimizationContext
	local resolved = resolveType(typeDescriptor, activeContext)
	if resolved.kind == "array" then
		local copy = table.create(resolved.length :: number)
		for index = 1, resolved.length :: number do
			copy[index] = cloneValue(resolved.elementType :: TypeDescriptor, value[index], activeContext)
		end
		return copy
	end
	if resolved.kind ~= "struct" then
		return value
	end
	local copy = {}
	for fieldName, fieldType in pairs(resolved.fields :: {[string]: TypeDescriptor}) do
		copy[fieldName] = cloneValue(fieldType, value[fieldName], activeContext)
	end
	return copy
end

function Arena:read(pointer: Pointer): any
	local state, block, info = validatePointer(self, pointer)
	local value = block.cells[info.index]
	return cloneValue(info.elementType, value, state.optimization)
end

function Arena:write(pointer: Pointer, value: any): ()
	local state, block, info = validatePointer(self, pointer)
	block.cells[info.index] = normalize(info.elementType, value, state.optimization)
end

function Arena:getField(pointer: Pointer, fieldName: string): any
	local state, block, info = validatePointer(self, pointer)
	local resolved = resolveType(info.elementType, state.optimization)
	assert(resolved.kind == "struct", "ForeignLuau: field access requires a pointer to a struct")
	local fieldType = (resolved.fields :: {[string]: TypeDescriptor})[fieldName]
	assert(fieldType ~= nil, "ForeignLuau: unknown field '" .. tostring(fieldName) .. "' in " .. resolved.name)
	return cloneValue(fieldType, block.cells[info.index][fieldName], state.optimization)
end

function Arena:setField(pointer: Pointer, fieldName: string, value: any): ()
	local state, block, info = validatePointer(self, pointer)
	local resolved = resolveType(info.elementType, state.optimization)
	assert(resolved.kind == "struct", "ForeignLuau: field access requires a pointer to a struct")
	local fieldType = (resolved.fields :: {[string]: TypeDescriptor})[fieldName]
	assert(fieldType ~= nil, "ForeignLuau: unknown field '" .. tostring(fieldName) .. "' in " .. resolved.name)
	block.cells[info.index][fieldName] = normalize(fieldType, value, state.optimization)
end

function Arena:free(pointer: Pointer): ()
	local state, block, info = validatePointer(self, pointer)
	assert(info.index == 1, "ForeignLuau: free requires the original allocation pointer")
	block.freed = true
	block.cells = {}
	state.blocks[info.blockId] = block
	state.activeAllocations -= 1
	state.bytesInUse -= block.byteSize
end

function Arena:stats(): ArenaStats
	local state = stateFor(self)
	return table.freeze({
		activeAllocations = state.activeAllocations,
		totalAllocations = state.totalAllocations,
		bytesInUse = state.bytesInUse,
		peakBytes = state.peakBytes,
	}) :: ArenaStats
end

function Arena:close(): ()
	local state = stateFor(self)
	for _, block in pairs(state.blocks) do
		if not block.freed then
			block.freed = true
			block.cells = {}
		end
	end
	state.activeAllocations = 0
	state.bytesInUse = 0
	state.closed = true
end

table.freeze(Arena)
return table.freeze(ForeignLuau) :: ForeignLuauAPI
