#include "Rules.h"

int dayplan_percent_complete(int complete, int total) {
    if (total <= 0 || complete <= 0) return 0;
    if (complete >= total) return 100;
    return (int)((100LL * complete) / total);
}
