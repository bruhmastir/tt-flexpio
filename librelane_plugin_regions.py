"""
LibreLane plugin: placement regions for RTL blocks (odb_regions.py). Inserted before global
placement through src/config.json's "meta" block; PL_REGIONS lists the regions.
"""
import os
from typing import List, Optional

from librelane.config import Variable
from librelane.steps import Step
from librelane.steps.odb import OdbpyStep

HERE = os.path.dirname(os.path.abspath(__file__))


@Step.factory.register()
class PlacementRegions(OdbpyStep):
    id = "Project.PlacementRegions"
    name = "Placement Regions for RTL Blocks"

    config_vars = [
        Variable("PL_REGIONS", Optional[List[str]], "Regions as \"name:x0,y0,x1,y1:regex\" (µm); cells whose RTL block matches the regex are kept inside.", default=None),
    ]

    def get_script_path(self):
        return os.path.join(HERE, "odb_regions.py")

    def get_command(self):
        cmd = super().get_command()
        for r in self.config["PL_REGIONS"] or []:
            cmd += ["--region", r]
        return cmd
