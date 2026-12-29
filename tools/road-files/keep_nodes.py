"""Copies the nodes that roads use. Usage: keep_nodes.py <roads> <nodes> <output>"""

import sys

import osmium


def keep(roads, nodes, output):
    used = osmium.IdTracker()
    for item in osmium.FileProcessor(roads, osmium.osm.WAY | osmium.osm.RELATION):
        used.add_references(item)
    with osmium.SimpleWriter(osmium.io.File(output, "pbf,add_metadata=false")) as writer:
        for node in osmium.FileProcessor(nodes, osmium.osm.NODE).with_filter(used.id_filter()):
            writer.add_node(node)


if __name__ == "__main__":
    keep(*sys.argv[1:])
