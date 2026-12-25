/*
 * Representative shader: commented-out uniforms, #if branches, macros.
uniform float InHeaderComment = 1.0;
 */
#include "ReShade.fxh"

#define UI_FLOAT(var, value) \
	uniform float var < ui_type = "slider"; > = value;
UI_FLOAT(FromMacro, 1.0)

uniform float SSDO_Power <
	ui_type = "drag";
	ui_min = 0.0; ui_max = (BUFFER_WIDTH * 0.5);
	ui_tooltip = "First line; with <markup> = \"quotes\" // no comment\n"
	             "uniform float InString = 9.0;";
	//ui_step = 0.1; >
> = 1.5; // uniform int InTrailingComment = 3;

uniform bool I_Ice <
	ui_label = "Ice";
> = !true;

/*
uniform bool Disabled <
	ui_label = "Disabled";
> = false;
*/
uniform int Mode < ui_type = "combo"; ui_items = "Off\0On\0"; > = 2;
uniform float3 Tint < ui_type = "color"; > = float3(0.1, 0.2, 0.3);
uniform float timer < source = "timer"; >;

#if DEPTH_AWARE
uniform float Radius = 2.0;
uniform float Bias = 0.1;
#else
uniform float Radius = 2.0;
uniform float Bias = 0.2;
#endif

float4 PS(float4 pos : SV_Position, uniform float param = 1.0) : SV_Target
{
	float not_uniform = 1.0;
	return not_uniform * param;
}
