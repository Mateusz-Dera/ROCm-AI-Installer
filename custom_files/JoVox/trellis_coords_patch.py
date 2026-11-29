#!/usr/bin/env python3
"""Adds --coords to trellis-cli: the sparse structure is read from a text file (one "x y z" per
line, a 64^3 grid as JoVox writes it) instead of being sampled by the sparse-structure flow.

The LR shape flow still runs, on the structure max-pooled to 32^3, because the mixed-resolution
texture path samples its PBR from it; the HR stage takes the 64^3 structure as it is, which is
what JoVox's own mesh stage does with the TRELLIS.2 1024 model."""
import pathlib
import sys

root = pathlib.Path(sys.argv[1])


def patch(rel, old, new, count=1):
    path = root / rel
    src = path.read_text()
    if new in src:
        return
    if src.count(old) != count:
        sys.exit(f"trellis_coords_patch: {rel}: expected {count} match(es), found {src.count(old)}")
    path.write_text(src.replace(old, new))


patch("include/trellis_args.h",
      "    bool voxply = false;",
      "    std::string coords;         // --coords: 64^3 structure, one \"x y z\" per line (skips the SS flow)\n"
      "    bool voxply = false;")

patch("src/trellis_args.cpp",
      '        "      --voxply            also dump the voxel point cloud as .ply\\n"',
      '        "      --coords FILE       64^3 sparse structure, one \\"x y z\\" per line (skips the SS flow)\\n"\n'
      '        "      --voxply            also dump the voxel point cloud as .ply\\n"')

patch("src/trellis_args.cpp",
      '        else if (a == "--voxply")               { p.voxply = true; }',
      '        else if (a == "--coords")               { const char* v = need(a.c_str()); if (!v) return false; p.coords = v; }\n'
      '        else if (a == "--voxply")               { p.voxply = true; }')

patch("src/trellis_cli.cpp",
      '    vector<std::array<int,3>> coords;\n'
      '    // Refine:',
      '    vector<std::array<int,3>> coords, coords64;\n'
      '    // Refine:')

patch("src/trellis_cli.cpp",
      '    printf("[3/6] sparse-structure flow + decode\\n");\n'
      '    {\n',
      '    if (!cfg.coords.empty()) {\n'
      '        printf("[3/6] sparse structure from %s\\n", cfg.coords.c_str());\n'
      '        FILE* cf = fopen(cfg.coords.c_str(), "r");\n'
      '        if (!cf) { fprintf(stderr, "cannot open %s\\n", cfg.coords.c_str()); return 1; }\n'
      '        std::set<std::array<int,3>> full, pooled;\n'
      '        int x, y, z;\n'
      '        while (fscanf(cf, "%d %d %d", &x, &y, &z) == 3) {\n'
      '            if (x < 0 || y < 0 || z < 0 || x > 63 || y > 63 || z > 63) {\n'
      '                fprintf(stderr, "coordinate %d %d %d is outside the 64^3 grid\\n", x, y, z); fclose(cf); return 1;\n'
      '            }\n'
      '            full.insert({x, y, z}); pooled.insert({x >> 1, y >> 1, z >> 1});\n'
      '        }\n'
      '        fclose(cf);\n'
      '        coords64.assign(full.begin(), full.end());\n'
      '        coords.assign(pooled.begin(), pooled.end());\n'
      '        printf("      %d voxels @res64 -> %d @res32\\n", (int)coords64.size(), (int)coords.size());\n'
      '    } else {\n'
      '    printf("[3/6] sparse-structure flow + decode\\n");\n'
      '    {\n')

patch("src/trellis_cli.cpp",
      '        coords = trellis::ss_coords(logits, 64, 32);\n'
      '    }\n',
      '        coords = trellis::ss_coords(logits, 64, 32);\n'
      '    }\n'
      '    }\n')

patch("src/trellis_cli.cpp",
      '        { trellis::Model m = trellis::Model::load(M + "/shape_dec.gguf", gpu);\n'
      '          hr_coords = trellis::shape_upsample(m, lr_dn, coords); m.free(); }\n',
      '        if (coords64.empty()) { trellis::Model m = trellis::Model::load(M + "/shape_dec.gguf", gpu);\n'
      '          hr_coords = trellis::shape_upsample(m, lr_dn, coords); m.free(); }\n')

patch("src/trellis_cli.cpp",
      '        int hr_res = hr_target;\n'
      '        shc = quantize_with_backoff(hr_coords, 512, hr_target, max_tok, pix, hr_res);\n',
      '        int hr_res = coords64.empty() ? hr_target : 1024;\n'
      '        if (!coords64.empty()) {\n'
      '            shc = coords64;\n'
      '            printf("      HR structure from --coords @res1024 (grid 64) = %d tokens\\n", (int)shc.size());\n'
      '        } else {\n'
      '        shc = quantize_with_backoff(hr_coords, 512, hr_target, max_tok, pix, hr_res);\n'
      '        }\n')

print("trellis.cpp --coords patch applied")
