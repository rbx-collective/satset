opt server_output = "server.luau"
opt client_output = "client.luau"

type Entity = struct {
    id: u8,
    x: u8,
    y: u8,
    z: u8,
    orientation: u8,
    animation: u8
}

type MixedStruct = struct {
    id: u8,
    health: u8,
    position: Vector3,
    velocity: Vector3,
    name: string.binary(0..32),
    isRunning: boolean,
    animation: u8,
    team: u8
}

event Booleans = {
    from: Client,
    type: Reliable,
    call: SingleSync,
    data: boolean[1000..1000]
}

event Entities = {
    from: Client,
    type: Reliable,
    call: SingleSync,
    data: Entity[100..100]
}

event Vectors = {
    from: Client,
    type: Reliable,
    call: SingleSync,
    data: Vector3[100..100]
}

event Strings = {
    from: Client,
    type: Reliable,
    call: SingleSync,
    data: string.binary(0..32)[100..100]
}

event Mixed = {
    from: Client,
    type: Reliable,
    call: SingleSync,
    data: MixedStruct
}

event SingleValue = {
    from: Client,
    type: Reliable,
    call: SingleSync,
    data: u8
}
