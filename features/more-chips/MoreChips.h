// Shared by F26/F27 and svc.more_chips: the More chip type and its guard sites.
#pragma once
#import "KTCV2Runtime.h"
#include "MoreChipRules.hpp"

namespace ktcv2 { namespace more_chips {
// The chip selection body looks the content type up in the applied snapshot by
// index path, so a removed chip never shifts what a tap opens (sites.json why).
constexpr uint16_t kGuards[] = {
    gen::kSite_more_chips_select_body, gen::kSite_more_chips_content_type_fields,
    gen::kSite_more_chips_view_fields, gen::kSite_more_chips_select_thunk,
    gen::kSite_tabbar_main_touch_up_inside,
};
}}  // namespace ktcv2::more_chips
