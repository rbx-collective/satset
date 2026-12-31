-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details

export type Connection = {
	Disconnect: (self: Connection) -> (),
}

export type Transport = {
	sendToServer: (self: Transport, reliable: boolean, payload: buffer) -> (),
	sendToClient: (self: Transport, reliable: boolean, player: Player, payload: buffer) -> (),
	sendToAllClients: (self: Transport, reliable: boolean, payload: buffer) -> (),
	onServer: (self: Transport, reliable: boolean, callback: (player: Player, payload: any) -> ()) -> Connection,
	onClient: (self: Transport, reliable: boolean, callback: (payload: any) -> ()) -> Connection,
}

export type ChannelTransport = {
	sendChannel: (reliable: boolean, payload: buffer) -> (),
	onChannel: (reliable: boolean, callback: (payload: buffer) -> ()) -> Connection,
	sendChannelToClient: ((reliable: boolean, player: Player, payload: buffer) -> ())?,
	sendChannelReady: (() -> ())?,
	onChannelReady: ((callback: (player: Player) -> ()) -> Connection)?,
}

local REQUIRED_METHODS = {
	"sendToServer",
	"sendToClient",
	"sendToAllClients",
	"onServer",
	"onClient",
}

local REQUIRED_CHANNEL_METHODS = {
	"sendChannel",
	"onChannel",
}

local OPTIONAL_CHANNEL_METHODS = {
	"sendChannelToClient",
	"sendChannelReady",
	"onChannelReady",
}

local Transport = {}

function Transport.assertValid(candidate: any): Transport
	assert(type(candidate) == "table", "[Satset] transport must be a table")

	for _, methodName in REQUIRED_METHODS do
		assert(type(candidate[methodName]) == "function", `[Satset] transport is missing {methodName}()`)
	end

	return candidate :: Transport
end

function Transport.assertValidChannel(candidate: any): ChannelTransport
	assert(type(candidate) == "table", "[Satset] channelTransport must be a table")

	for _, methodName in REQUIRED_CHANNEL_METHODS do
		assert(type(candidate[methodName]) == "function", `[Satset] channelTransport is missing {methodName}()`)
	end

	for _, methodName in OPTIONAL_CHANNEL_METHODS do
		local fn = candidate[methodName]
		if fn ~= nil then
			assert(type(fn) == "function", `[Satset] channelTransport.{methodName} must be a function`)
		end
	end

	return candidate :: ChannelTransport
end

return Transport
