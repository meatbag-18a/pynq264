import json
D = "/home/user/projects/fpga-video-mirror/pynq/opt/share/nextpnr/prjxray-db/zynq7"
j = json.load(open(D + "/tile_type_HCLK_IOI3.json"))
for s in j["sites"]:
    if s["type"] in ("BUFIO", "BUFR"):
        print(s["name"], s["prefix"], s["x_coord"], s["y_coord"], s["site_pins"])
