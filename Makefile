SPCOMP ?= spcomp64

fkz-missedby.smx: FORCE
	$(SPCOMP) fkz-missedby.sp -igokz/addons/sourcemod/scripting/include -o$@

FORCE:
