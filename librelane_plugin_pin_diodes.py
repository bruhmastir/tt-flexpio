"""
LibreLane plugin: an antenna diode beside chosen macro input pins (see odb_pin_diodes.py for what
the script does and why).

Project.PinDiodeInsertion is built like LibreLane's Odb.HeuristicDiodeInsertion: the odb script,
then detailed placement to legalise the new cells, then global routing again. src/config.json's
"meta" block runs it right after Odb.HeuristicDiodeInsertion (which this design leaves off), so
it comes after the first global routing and before antenna repair. With PIN_DIODES empty it does
nothing.
"""
import os
from typing import List

from librelane.config import Variable
from librelane.logging import info
from librelane.steps import Step
from librelane.steps.odb import OdbpyStep
from librelane.steps.openroad import DetailedPlacement, GlobalRouting
from librelane.steps.step import CompositeStep

HERE = os.path.dirname(os.path.abspath(__file__))


@Step.factory.register()
class PinDiodePlacement(OdbpyStep):
    id = "Project.PinDiodePlacement"
    name = "Antenna diodes beside chosen macro input pins"

    config_vars = [
        Variable("PIN_DIODES", List[str], "Macro input pins (inst/pin) that each get an antenna diode on the nearest cell row.", default=[]),
    ]

    def get_script_path(self):
        return os.path.join(HERE, "odb_pin_diodes.py")

    def get_command(self):
        cmd = super().get_command() + ["--cell", self.config["DIODE_CELL"]]
        for p in self.config["PIN_DIODES"]:
            cmd += ["--pin", p]
        return cmd


@Step.factory.register()
class PinDiodeInsertion(CompositeStep):
    id = "Project.PinDiodeInsertion"
    name = "Pin Diode Insertion"

    Steps = [
        PinDiodePlacement,
        DetailedPlacement,
        GlobalRouting,
    ]

    def run(self, state_in, **kwargs):
        if not self.config["PIN_DIODES"] or self.config["DIODE_CELL"] is None:
            info(f"'PIN_DIODES' empty or 'DIODE_CELL' not set. Skipping '{self.id}'…")
            return {}, {}
        return super().run(state_in, **kwargs)
