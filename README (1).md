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

## R code

The page includes the full R script, `od_congestion.R`, with buttons to copy it or download
it as a file. The script places vertices in a bounding box, queries every pair at a peak and
a free-flow departure time through the Google Routes API (`computeRouteMatrix`), and
computes the delay, TTI, CI and log index for each pair and each origin. With
`simulate = TRUE` (the default) it uses synthetic travel times and needs no API key.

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
