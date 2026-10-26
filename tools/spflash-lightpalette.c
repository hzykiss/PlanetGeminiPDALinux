/* Neutralize SP Flash Tool's partial dark QPalette overrides on Linux.
 * The app calls QPalette::setBrush() to build a dark palette but leaves
 * Base/AlternateBase light, producing white text on white backgrounds.
 * Ignoring those calls keeps Qt's default (light) palette. */
__attribute__((visibility("default")))
void _ZN8QPalette8setBrushENS_10ColorGroupENS_9ColorRoleERK6QBrush(void *self, int cg, int cr, const void *brush)
{
    (void)self; (void)cg; (void)cr; (void)brush;
}
