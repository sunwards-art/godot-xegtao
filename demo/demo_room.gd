extends Node3D

## Test room for the demo and the comparison harness: walls, columns, stairs,
## a cluster of spheres and a block, all one plain material so AO is easy to see.


func _ready() -> void:
	_build_room()


func _build_room() -> void:
	var white := StandardMaterial3D.new()
	white.albedo_color = Color(0.82, 0.82, 0.8)
	_box(Vector3(0.0, -0.1, 0.0), Vector3(20.0, 0.2, 20.0), white) # floor
	_box(Vector3(0.0, 3.0, -6.0), Vector3(14.0, 6.0, 0.3), white) # back wall
	_box(Vector3(-7.0, 3.0, 0.0), Vector3(0.3, 6.0, 12.0), white) # side wall
	for i: int in range(5):
		_box(Vector3(-4.0 + float(i) * 2.2, 2.0, -3.0), Vector3(0.5, 4.0, 0.5), white) # columns
	for i: int in range(8):
		_box(Vector3(3.5, 0.15 + float(i) * 0.3, 1.5 - float(i) * 0.35), Vector3(2.0, 0.3, 0.35), white) # stairs
	var cluster := [Vector3(-3.0, 0.5, 2.0), Vector3(-2.1, 0.4, 2.3), Vector3(-2.6, 0.35, 2.9), Vector3(-2.5, 1.2, 2.4)]
	for p: Vector3 in cluster:
		var mi := MeshInstance3D.new()
		var sphere := SphereMesh.new()
		sphere.radius = p.y if p.y < 1.0 else 0.4
		sphere.height = sphere.radius * 2.0
		sphere.material = white
		mi.mesh = sphere
		mi.position = p
		add_child(mi)
	_box(Vector3(0.0, 0.45, 3.0), Vector3(3.0, 0.9, 1.2), white) # table-like block
	_box(Vector3(0.0, 1.0, 3.0), Vector3(0.2, 0.2, 0.2), white)


func _box(pos: Vector3, size: Vector3, mat: Material) -> void:
	var mi := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	mesh.material = mat
	mi.mesh = mesh
	mi.position = pos
	add_child(mi)
