# Measuring congestion from a Google travel time matrix

An interactive worked example of the two-scenario method (Cohen & Gil, 2020): every
origin–destination pair of eight vertices in a bounding box is queried at a peak and at a
free-flow departure time, and the ratio of the two travel times gives a travel time index
(TTI) for each pair and each origin.

The page has no build step and no external libraries: `index.html` is the whole site.

## Publish on GitHub Pages

1. Create a repository on GitHub and add `index.html` (and this README) to the root of
   the `main` branch.
2. In the repository, go to **Settings → Pages**.
3. Under **Build and deployment**, set **Source** to *Deploy from a branch*, choose
   `main` and `/ (root)`, and save.
4. After a minute or two the site is live at
   `https://<your-user-name>.github.io/<repository-name>/`.

To preview locally, open `index.html` in a browser.

## Show your own results

The companion scripts `od_congestion.py` and `od_congestion.R` query the Google Routes API
and write `vertices.csv` and `pairs.csv`. Under **Use your own results** on the page,
choose both files and select **Show my results**. The files are read in the browser and
not uploaded anywhere.

Expected columns:

| File | Required columns | Optional |
|---|---|---|
| `vertices.csv` | `id`, `lon`, `lat` | — |
| `pairs.csv` | `origin`, `destination`, `t_peak_min`, `t_free_min` | `valid`, `distance_km` |

Rows with `valid` = `FALSE`, a missing time, or `origin` equal to `destination` are left out.
The matrix is drawn for up to 16 vertices; larger data sets show the map and the table only.

## Note on the default example

The vertex coordinates are illustrative and the travel times are simulated, not Google
output: free-flow time is 1.5 minutes of start and end time plus road distance
(1.35 × straight-line) at 40 km/h, and the peak slows the moving part of a trip more for
routes passing near the centre.

## References

- Cohen, J., & Gil, J. (2020). Mapping the spatial distribution of the effects of urban
  traffic congestion: methodological exploration using web based services. *IOP Conference
  Series: Earth and Environmental Science*, 588(3), 032059.
  https://doi.org/10.1088/1755-1315/588/3/032059
- Wang, F., & Xu, Y. (2011). Estimating O–D travel time matrix by Google Maps API:
  implementation, advantages, and implications. *Annals of GIS*, 17(4), 199–209.
  https://doi.org/10.1080/19475683.2011.625977
- Google Routes API, `computeRouteMatrix`:
  https://developers.google.com/maps/documentation/routes/compute_route_matrix
