extends SceneTree

## Prints a scene's bounds, mesh and triangle counts and a sample of its materials,
## to check the import scale and pick camera views.
##   godot --headless --path . -s res://compare/inspect_scene.gd -- <scene>


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	# Deferred: global transforms aren't valid yet inside _initialize().
	var path: String = OS.get_cmdline_user_args()[0]
	var scene: Node = (load(path) as PackedScene).instantiate()
	root.add_child(scene)
	var bounds := AABB()
	var first: bool = true
	var meshes: int = 0
	var triangles: int = 0
	var materials: Dictionary = {}
	var stack: Array[Node] = [scene]
	while not stack.is_empty():
		var node: Node = stack.pop_back()
		stack.append_array(node.get_children())
		if node is MeshInstance3D and (node as MeshInstance3D).mesh != null:
			var mi := node as MeshInstance3D
			meshes += 1
			var box: AABB = mi.global_transform * mi.mesh.get_aabb()
			bounds = box if first else bounds.merge(box)
			first = false
			for s: int in range(mi.mesh.get_surface_count()):
				var arrays: Array = mi.mesh.surface_get_arrays(s)
				var idx: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
				triangles += (idx.size() if not idx.is_empty() else (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()) / 3
				var mat: Material = mi.get_active_material(s)
				if mat != null and not materials.has(mat.resource_name):
					materials[mat.resource_name] = mat
	print("meshes=%d triangles=%d" % [meshes, triangles])
	print("bounds position=%s size=%s center=%s" % [bounds.position, bounds.size, bounds.get_center()])
	print("materials=%d" % materials.size())
	var shown: int = 0
	for name: String in materials:
		var m: Material = materials[name]
		if m is BaseMaterial3D and shown < 6:
			var b := m as BaseMaterial3D
			print("  %s albedo_tex=%s normal=%s ao=%s rough_tex=%s transparency=%d" % [
				name, b.albedo_texture != null, b.normal_enabled, b.ao_enabled,
				b.roughness_texture != null, b.transparency])
			shown += 1
	quit()
