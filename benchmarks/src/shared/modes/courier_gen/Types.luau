--!strict

--[=[
	Types: the schema's types, for code that runs on both sides

	Made by the Courier compiler from a schema: change the schema and compile again rather than
	editing this file
--]=]

local Courier = require("./Courier")

export type Future<T...> = Courier.Future<T...>

type function PickCall(Union: type, Name: type)
	local Variants = if Union:is("union") then Union:components() else { Union }
	for _, Variant in Variants do
		if Variant:readproperty(types.singleton("Name")) == Name then
			return Variant
		end
	end
	if Name:is("singleton") then
		error(`no event is named {Name:value()}`)
	end
	error("Call takes an event's name in quotes")
end

export type Calls = { read Name: "Booleans", read Player: Player, Args: { Data: { boolean } }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "Entities", read Player: Player, Args: { Data: { Entity } }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "Vectors", read Player: Player, Args: { Data: { Vector3 } }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "Strings", read Player: Player, Args: { Data: { string } }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "Mixed", read Player: Player, Args: { Data: MixedStruct }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "SingleValue", read Player: Player, Args: { Data: number }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
export type Call<N> = PickCall<Calls, N>

export type Entity = {
	id: number,
	x: number,
	y: number,
	z: number,
	orientation: number,
	animation: number,
}
export type MixedStruct = {
	id: number,
	health: number,
	position: Vector3,
	velocity: Vector3,
	name: string,
	isRunning: boolean,
	animation: number,
	team: number,
}

return {}
